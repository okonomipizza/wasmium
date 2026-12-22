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
/// `build.zig` が `build.zig.zon` の `.version` から自動注射する
/// （`wasmium_build_options.version`）。オプションが無い環境（直接
/// `zig test` 等）では "0.0.0" にフォールバックする。
pub const engine_version: []const u8 = if (@hasDecl(@import("wasmium_build_options"), "version"))
    @import("wasmium_build_options").version
else
    "0.0.0";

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
///   - v7: GC 対応（Store に struct/array ヒープ列を追加、
///         Value に struct_ref / array_ref / i31 タグを追加）。
///         payload 配置が非互換なため、旧バージョンの snapshot は
///         `error.UnsupportedVersion` で明示的に拒否する（互換リーダは持たない）。
///   - v8: exception handling 対応（Store に tag/exn 列を追加、
///         Module に tags を追加、Value に exnref タグを追加）。
///   - v9: issue 0003/0007 の WASI 拡張（WasiCtx に stdin と fd テーブルを
///         追加）と issue 0008 のホスト extra セクション（ヘッダ TLV）対応。
///         旧 v8 の snapshot は `error.UnsupportedVersion` で拒否する。
pub const format_version: u32 = 9;

/// ヘッダの TLV セクション種別。
const SECTION_ENGINE_VERSION: u8 = 1;
/// issue 0008: ホストが `snapshotWith(alloc, extra)` で埋め込んだ任意の
/// バイト列（zatta の権限/エージェント状態のシリアライズ等）。
const SECTION_HOST_EXTRA: u8 = 2;

/// ヘッダから `SECTION_HOST_EXTRA` セクションを取り出す（無ければ null）。
/// 返り値はヘッダ内の借用スライス。
pub fn findHostExtra(header: []const u8) DeserializeError!?[]const u8 {
    var hr = Reader{ .bytes = header };
    while (hr.remaining() > 0) {
        const stype = try hr.byte();
        const len = try hr.int(u32);
        const data = try hr.take(@intCast(len));
        if (stype == SECTION_HOST_EXTRA) return data;
    }
    return null;
}

/// ヘッダの `SECTION_ENGINE_VERSION` を取り出す（無ければ null）。
pub fn findEngineVersion(header: []const u8) DeserializeError!?[]const u8 {
    var hr = Reader{ .bytes = header };
    while (hr.remaining() > 0) {
        const stype = try hr.byte();
        const len = try hr.int(u32);
        const data = try hr.take(@intCast(len));
        if (stype == SECTION_ENGINE_VERSION) return data;
    }
    return null;
}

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
    /// 宣言されたサブタイプ関係が不正（循環・final スーパータイプ・複合型不一致等）。
    InvalidSubtype,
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
    /// FuncInst.code.host が host 関数レジストリの表現範囲（0..255）外。
    InvalidHostIndex,
    /// issue 0008: snapshot の engine_version が現在のエンジンバージョンと
    /// 一致しない（semver の不一致は拒否する方針）。
    EngineVersionMismatch,
    TrailingData,
};

/// 直列化のエラー。`Allocator.Error` に加え、直列化できない値を含む Store を
/// snapshot しようとした場合のエラーを持つ。
pub const SerializeError = error{
    /// externref はプロセス内のホスト不透明ポインタであり、snapshot に
    /// 直列化できない（externref のグローバル値やテーブル要素）。
    ExternRefNotSerializable,
} || std.mem.Allocator.Error;

/// `@typeInfo(T).@"enum"` のフィールド名の一覧を返す（Zig 0.16/0.17 両対応）。
/// 0.17 では `field_names`、0.16 では `fields`（`name` を持つ要素）になる。
fn enumFieldNames(comptime info: anytype) []const []const u8 {
    const TI = @TypeOf(info);
    if (comptime @hasField(TI, "field_names")) return info.field_names;
    if (comptime @hasField(TI, "fields")) {
        comptime var names: [info.fields.len][]const u8 = undefined;
        inline for (info.fields, 0..) |f, i| names[i] = f.name;
        return &names;
    }
    @compileError("unsupported enum type info");
}

/// `@typeInfo(T).@"enum"` の添字 `i` のフィールド値（Zig 0.16/0.17 両対応）。
fn enumFieldValue(comptime info: anytype, comptime i: usize) comptime_int {
    const TI = @TypeOf(info);
    if (comptime @hasField(TI, "field_values")) return info.field_values[i];
    return info.fields[i].value;
}

/// `@typeInfo(T).@"struct"` のフィールド名の一覧を返す（Zig 0.16/0.17 両対応）。
fn structFieldNames(comptime info: anytype) []const []const u8 {
    const TI = @TypeOf(info);
    if (comptime @hasField(TI, "field_names")) return info.field_names;
    if (comptime @hasField(TI, "fields")) {
        comptime var names: [info.fields.len][]const u8 = undefined;
        inline for (info.fields, 0..) |f, i| names[i] = f.name;
        return &names;
    }
    @compileError("unsupported struct type info");
}

/// `@typeInfo(T).@"struct"` のフィールド型の一覧を返す（Zig 0.16/0.17 両対応）。
fn structFieldTypes(comptime info: anytype) []const type {
    const TI = @TypeOf(info);
    if (comptime @hasField(TI, "field_types")) return info.field_types;
    if (comptime @hasField(TI, "fields")) {
        comptime var types: [info.fields.len]type = undefined;
        inline for (info.fields, 0..) |f, i| types[i] = f.type;
        return &types;
    }
    @compileError("unsupported struct type info");
}

/// `@typeInfo(T).@"union"` のフィールド名の一覧を返す（Zig 0.16/0.17 両対応）。
fn unionFieldNames(comptime info: anytype) []const []const u8 {
    return structFieldNames(info);
}

/// `@typeInfo(T).@"union"` のフィールド型の一覧を返す（Zig 0.16/0.17 両対応）。
fn unionFieldTypes(comptime info: anytype) []const type {
    return structFieldTypes(info);
}

/// enum 型のフィールド名の一覧（Zig 0.16/0.17 両対応）。`enumFieldNames` の
/// 型から直接呼ぶための便利版。
pub fn enumFieldNamesOf(comptime T: type) []const [:0]const u8 {
    const info = @typeInfo(T).@"enum";
    if (comptime @hasField(@TypeOf(info), "field_names")) return info.field_names;
    return blk: {
        const names = comptime array: {
            var result: [info.fields.len][:0]const u8 = undefined;
            for (info.fields, 0..) |f, i| result[i] = f.name;
            break :array result;
        };
        break :blk &names;
    };
}

/// enum 型のフィールド数（Zig 0.16/0.17 両対応）。
pub fn enumFieldCount(comptime T: type) usize {
    return enumFieldNamesOf(T).len;
}

/// enum / union のタグが v8 のワイヤ表現（宣言順）と一致することを固定する。
fn assertWireTags(comptime T: type, comptime expected: []const []const u8) void {
    const info = switch (@typeInfo(T)) {
        .@"union" => @typeInfo(std.meta.Tag(T)).@"enum",
        .@"enum" => @typeInfo(T).@"enum",
        else => @compileError("not enum/union: " ++ @typeName(T)),
    };
    const names = comptime enumFieldNames(info);
    if (names.len != expected.len) @compileError("wire tag count changed: " ++ @typeName(T));
    inline for (expected, 0..) |name, i| {
        if (!std.mem.eql(u8, names[i], name) or enumFieldValue(info, i) != i) {
            @compileError("wire tag order changed: " ++ @typeName(T));
        }
    }
}

fn assertFieldOrder(comptime T: type, comptime expected: []const []const u8) void {
    const names = comptime structFieldNames(@typeInfo(T).@"struct");
    if (names.len != expected.len) @compileError("field count changed: " ++ @typeName(T));
    inline for (expected, 0..) |name, i| {
        if (!std.mem.eql(u8, names[i], name)) {
            @compileError("field order changed: " ++ @typeName(T));
        }
    }
}

comptime {
    assertWireTags(store.Code, &.{ "wasm", "host" });
    assertWireTags(module.SegMode, &.{ "active", "passive", "declarative" });
    assertWireTags(module.StorageType, &.{ "i8", "i16", "val" });
    assertWireTags(module.CompositeType, &.{ "func", "struct_", "array" });
    assertWireTags(module.ImportDesc, &.{ "func", "table", "mem", "global", "tag" });
    assertWireTags(module.ExportDesc, &.{ "func", "table", "mem", "global", "tag" });
    assertWireTags(instance.Extern, &.{ "func", "mem", "global", "table", "tag" });
    assertWireTags(module.Elem.Init, &.{ "funcs", "exprs" });

    assertFieldOrder(store.FuncInst, &.{ "type", "code" });
    assertFieldOrder(store.MemInst, &.{ "type", "data" });
    assertFieldOrder(store.GlobalInst, &.{ "value", "mutable" });
    assertFieldOrder(store.StructInst, &.{ "module_idx", "type_idx", "fields" });
    assertFieldOrder(store.ArrayInst, &.{ "module_idx", "type_idx", "elements" });
    assertFieldOrder(store.TagInst, &.{"type"});
    assertFieldOrder(store.ExnInst, &.{ "tag", "payload" });
    assertFieldOrder(module.FuncType, &.{ "params", "results" });
    assertFieldOrder(module.TagType, &.{"params"});
    assertFieldOrder(module.SubType, &.{ "final", "supertypes", "composite" });
    assertFieldOrder(module.FieldType, &.{ "storage", "mutable" });
    assertFieldOrder(module.StructType, &.{"fields"});
    assertFieldOrder(module.ArrayType, &.{"field"});
    assertFieldOrder(module.RecGroup, &.{ "start", "count" });
    assertFieldOrder(module.TableType, &.{ "elem_type", "limits" });
    assertFieldOrder(module.MemType, &.{"limits"});
    assertFieldOrder(module.GlobalType, &.{ "val_type", "mutable" });
    assertFieldOrder(module.Import, &.{ "module", "name", "desc" });
    assertFieldOrder(module.Export, &.{ "name", "desc" });
    assertFieldOrder(module.Global, &.{ "type", "init" });
    assertFieldOrder(module.LocalDecl, &.{ "count", "val_type" });
    assertFieldOrder(module.FunctionBody, &.{ "locals", "code" });
    assertFieldOrder(module.Elem, &.{ "mode", "table_idx", "offset", "init" });
    assertFieldOrder(module.Data, &.{ "mode", "mem_idx", "offset", "bytes" });
    assertFieldOrder(Module, &.{
        "types", "rec_groups", "imports",    "funcs", "tables",
        "mems",  "globals",    "exports",    "start", "bodies",
        "elems", "data",       "data_count", "tags",
    });
}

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
    return buildHeaderWithExtra(alloc, null);
}

/// ホスト extra（issue 0008）付きのヘッダを組み立てる。
fn buildHeaderWithExtra(alloc: std.mem.Allocator, extra: ?[]const u8) std.mem.Allocator.Error![]u8 {
    var header = std.ArrayList(u8).empty;
    errdefer header.deinit(alloc);
    var hw = Writer{ .alloc = alloc, .list = &header };
    try writeSection(&hw, SECTION_ENGINE_VERSION, engine_version);
    if (extra) |e| try writeSection(&hw, SECTION_HOST_EXTRA, e);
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

/// issue 0008: snapshot の `engine_version` が現在の `engine_version` と
/// 一致するかを確認する。ヘッダに engine_version セクションが無い古い
/// snapshot は許容する（互換のため）。一致しなければ `error.EngineVersionMismatch`。
fn checkEngineVersion(header: []const u8) DeserializeError!void {
    const ver = (try findEngineVersion(header)) orelse return;
    if (!std.mem.eql(u8, ver, engine_version)) return error.EngineVersionMismatch;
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

    fn boolean(self: *Writer, v: bool) std.mem.Allocator.Error!void {
        try self.byte(@intFromBool(v));
    }

    fn optAddr(self: *Writer, addr: ?u32) std.mem.Allocator.Error!void {
        if (addr) |a| {
            try self.byte(1);
            try self.int(u32, a);
        } else {
            try self.byte(0);
        }
    }
};

/// comptime リフレクションで struct / union / slice をワイヤ形式どおりに書く。
/// 特殊な型（Value / ValType / Limits）は専用エンコーダへ委譲する。
fn writeAuto(w: *Writer, comptime T: type, v: T) SerializeError!void {
    if (T == bool) {
        try w.boolean(v);
        return;
    }
    if (T == module.ValType) {
        try writeValType(w, v);
        return;
    }
    if (T == module.Limits) {
        try writeLimits(w, v);
        return;
    }
    if (T == Value) {
        try writeValue(w, v);
        return;
    }
    switch (@typeInfo(T)) {
        .int => try w.int(T, v),
        .@"enum" => try w.byte(@intCast(@intFromEnum(v))),
        .optional => |opt| {
            if (opt.child != u32) @compileError("unsupported optional: " ++ @typeName(T));
            try w.optAddr(v);
        },
        .@"struct" => |info| {
            const names = comptime structFieldNames(info);
            const types = comptime structFieldTypes(info);
            inline for (names, types) |name, ftype| {
                try writeAuto(w, ftype, @field(v, name));
            }
        },
        .@"union" => {
            try w.byte(@intCast(@intFromEnum(std.meta.activeTag(v))));
            switch (v) {
                inline else => |payload| {
                    const P = @TypeOf(payload);
                    if (P != void) try writeAuto(w, P, payload);
                },
            }
        },
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("unsupported pointer: " ++ @typeName(T));
            if (ptr.child == u8) {
                try writeBlob(w, v);
            } else {
                try w.int(u32, @intCast(v.len));
                for (v) |item| try writeAuto(w, ptr.child, item);
            }
        },
        else => @compileError("unsupported snapshot type: " ++ @typeName(T)),
    }
}

fn writeList(w: *Writer, comptime T: type, items: []const T) SerializeError!void {
    try w.int(u32, @intCast(items.len));
    for (items) |item| try writeAuto(w, T, item);
}

fn containsValue(comptime T: type) bool {
    @setEvalBranchQuota(100000);
    if (T == Value) return true;
    return switch (@typeInfo(T)) {
        .optional => |opt| containsValue(opt.child),
        .array => |arr| containsValue(arr.child),
        .pointer => |ptr| ptr.size == .slice and containsValue(ptr.child),
        .@"struct" => |info| blk: {
            const types = comptime structFieldTypes(info);
            inline for (types) |ftype| if (containsValue(ftype)) break :blk true;
            break :blk false;
        },
        .@"union" => |info| blk: {
            const types = comptime unionFieldTypes(info);
            inline for (types) |ftype| if (containsValue(ftype)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// Allocator.Error だけを返す既存ヘルパ用の薄いラッパ。
/// Module / Instance / WasiCtx には externref 値が現れないため unreachable。
fn writeAutoAlloc(w: *Writer, comptime T: type, v: T) std.mem.Allocator.Error!void {
    if (comptime containsValue(T)) @compileError("writeAutoAlloc cannot serialize a type containing Value: " ++ @typeName(T));
    writeAuto(w, T, v) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ExternRefNotSerializable => unreachable,
    };
}

fn writeSection(w: *Writer, stype: u8, data: []const u8) std.mem.Allocator.Error!void {
    try w.byte(stype);
    try w.int(u32, @intCast(data.len));
    try w.bytes(data);
}

fn writeStoreBody(w: *Writer, s: *const Store) SerializeError!void {
    try writeList(w, store.FuncInst, s.funcs.items);
    try writeList(w, store.MemInst, s.mems.items);
    try writeList(w, store.GlobalInst, s.globals.items);
    try w.int(u32, @intCast(s.tables.items.len));
    for (s.tables.items) |t| try writeTable(w, t);
    try w.int(u32, @intCast(s.datas.items.len));
    for (s.datas.items) |d| try writeData(w, d);
    try w.int(u32, @intCast(s.elems.items.len));
    for (s.elems.items) |e| try writeElem(w, e);
    try writeList(w, store.StructInst, s.structs.items);
    try writeList(w, store.ArrayInst, s.arrays.items);
    try writeList(w, store.TagInst, s.tags.items);
    try writeList(w, store.ExnInst, s.exns.items);
}

fn writeTable(w: *Writer, t: store.TableInst) SerializeError!void {
    try writeValType(w, t.type.elem_type);
    try writeLimits(w, t.type.limits);
    switch (t.elements) {
        .funcs => try w.byte(0),
        .externs => return error.ExternRefNotSerializable,
        .values => try w.byte(2),
    }
    try w.int(u32, @intCast(t.len()));
    switch (t.elements) {
        .funcs => |es| for (es) |e| try w.optAddr(e),
        .values => |vs| for (vs) |v| try writeValue(w, v),
        .externs => unreachable,
    }
}

fn writeData(w: *Writer, d: store.DataInst) std.mem.Allocator.Error!void {
    try w.boolean(d.dropped);
    try writeBlob(w, d.bytes);
}

fn writeElem(w: *Writer, e: store.ElemInst) SerializeError!void {
    try w.boolean(e.dropped);
    try writeAuto(w, []u32, e.funcs);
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

fn writeValue(w: *Writer, v: Value) SerializeError!void {
    // タグは ValueTag の enum 順（i32=0, …, v128=6, struct_ref=7, array_ref=8, i31=9）。
    // 浮動小数は @bitCast で生ビットを保存（NaN ペイロード・±0 を壊さない）。
    // funcref/struct_ref/array_ref は null フラグ + アドレス。
    // externref はポインタであり直列化不可。
    try w.byte(@intFromEnum(std.meta.activeTag(v)));
    switch (v) {
        .i32 => |x| try w.int(i32, x),
        .i64 => |x| try w.int(i64, x),
        .f32 => |x| try w.int(u32, @bitCast(x)),
        .f64 => |x| try w.int(u64, @bitCast(x)),
        .funcref => |a| try w.optAddr(a),
        .externref => return error.ExternRefNotSerializable,
        .v128 => |x| try w.bytes(&x),
        .struct_ref => |a| try w.optAddr(a),
        .array_ref => |a| try w.optAddr(a),
        .i31 => |x| try w.int(u32, @as(u32, x) & 0x7FFFFFFF),
        .exnref => |a| try w.optAddr(a),
    }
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

    fn optAddr(self: *Reader) DeserializeError!?u32 {
        return if (try self.boolean()) try self.int(u32) else null;
    }
};

/// 先頭で要素数（count）を読まずに、既に読んだ `n` 個を `readOne` で読む。
fn readSliceN(a: std.mem.Allocator, r: *Reader, comptime T: type, n: usize, comptime readOne: fn (*Reader) DeserializeError!T) DeserializeError![]T {
    const items = try a.alloc(T, n);
    errdefer a.free(items);
    for (items) |*item| item.* = try readOne(r);
    return items;
}

/// 要素数（count）+ 要素列を `a` 所有のスライスとして読む。
fn readSlice(a: std.mem.Allocator, r: *Reader, comptime T: type, comptime readOne: fn (*Reader) DeserializeError!T) DeserializeError![]T {
    return readSliceN(a, r, T, try r.count(), readOne);
}

/// comptime リフレクションで struct / union / slice を読み戻す。
/// writeAuto と対になる。所有スライスは `a` から確保する。struct / slice の
/// 途中失敗時は既に読んだフィールドを自動解放しないため、非アリーナの
/// allocator を使う呼び出し側は失敗時の後始末に責任を持つこと。
fn readAuto(a: std.mem.Allocator, r: *Reader, comptime T: type) DeserializeError!T {
    if (T == bool) return r.boolean();
    if (T == module.ValType) return readValType(r);
    if (T == module.Limits) return readLimits(r);
    if (T == Value) return readValue(r);
    switch (@typeInfo(T)) {
        .int => return r.int(T),
        .@"enum" => {
            return std.enums.fromInt(T, try r.byte()) orelse return autoInvalidTagError(T);
        },
        .optional => |opt| {
            if (opt.child != u32) @compileError("unsupported optional: " ++ @typeName(T));
            return r.optAddr();
        },
        .@"struct" => |info| {
            var result: T = undefined;
            const names = comptime structFieldNames(info);
            const types = comptime structFieldTypes(info);
            inline for (names, types) |name, ftype| {
                @field(result, name) = try readAuto(a, r, ftype);
            }
            return result;
        },
        .@"union" => {
            const tag = std.enums.fromInt(std.meta.Tag(T), try r.byte()) orelse return autoInvalidTagError(T);
            return switch (tag) {
                inline else => |t| blk: {
                    const name = @tagName(t);
                    const P = autoUnionPayloadType(T, name);
                    if (P == void) break :blk @unionInit(T, name, {});
                    break :blk @unionInit(T, name, try readAuto(a, r, P));
                },
            };
        },
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("unsupported pointer: " ++ @typeName(T));
            if (ptr.child == u8) return readBlob(a, r);
            const n = try r.count();
            const items = try a.alloc(ptr.child, n);
            errdefer a.free(items);
            for (items) |*item| item.* = try readAuto(a, r, ptr.child);
            return items;
        },
        else => @compileError("unsupported snapshot type: " ++ @typeName(T)),
    }
}

fn autoInvalidTagError(comptime T: type) DeserializeError {
    if (T == module.ImportDesc) return error.InvalidImportTag;
    if (T == module.ExportDesc) return error.InvalidExportTag;
    if (T == instance.Extern) return error.InvalidExternTag;
    if (T == store.Code) return error.InvalidCodeTag;
    return error.InvalidValType;
}

fn autoUnionPayloadType(comptime T: type, comptime name: []const u8) type {
    const info = @typeInfo(T).@"union";
    const names = comptime unionFieldNames(info);
    const types = comptime unionFieldTypes(info);
    inline for (names, types) |n, ftype| {
        if (std.mem.eql(u8, n, name)) return ftype;
    }
    @compileError("unknown union field: " ++ name);
}

fn readOptAddr(r: *Reader) DeserializeError!?u32 {
    return r.optAddr();
}

fn readU32(r: *Reader) DeserializeError!u32 {
    return r.int(u32);
}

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

fn skipSections(header: []const u8) DeserializeError!void {
    var hr = Reader{ .bytes = header };
    while (hr.remaining() > 0) {
        _ = try hr.byte(); // セクション種別（未知はスキップ＝前方互換）
        const len = try hr.int(u32);
        _ = try hr.take(@intCast(len));
    }
}

fn readStoreItems(
    alloc: std.mem.Allocator,
    r: *Reader,
    s: *Store,
    comptime readOne: fn (std.mem.Allocator, *Reader, *Store) DeserializeError!void,
) DeserializeError!void {
    const n = try r.int(u32);
    var i: u32 = 0;
    while (i < n) : (i += 1) try readOne(alloc, r, s);
}

fn readFuncInto(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const f = try readFunc(s.type_arena.allocator(), r);
    try s.funcs.append(alloc, f);
}

fn readGlobalInto(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    try s.globals.append(alloc, try readGlobal(r));
}

fn readStoreBody(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    try readStoreItems(alloc, r, s, readFuncInto);
    try readStoreItems(alloc, r, s, readMem);
    try readStoreItems(alloc, r, s, readGlobalInto);
    try readStoreItems(alloc, r, s, readTable);
    try readStoreItems(alloc, r, s, readData);
    try readStoreItems(alloc, r, s, readElem);
    try readStoreItems(alloc, r, s, readStruct);
    try readStoreItems(alloc, r, s, readArray);
    try readStoreItems(alloc, r, s, readTag);
    try readStoreItems(alloc, r, s, readExn);
}

fn readFunc(a: std.mem.Allocator, r: *Reader) DeserializeError!store.FuncInst {
    const params = try readSlice(a, r, ValType, readValType);
    errdefer a.free(params);
    const results = try readSlice(a, r, ValType, readValType);
    errdefer a.free(results);
    const code = try readAuto(a, r, store.Code);
    return .{ .type = .{ .params = params, .results = results }, .code = code };
}

fn readLimits(r: *Reader) DeserializeError!module.Limits {
    const addr_type = try decodeAddrType(try r.byte());
    const min = try r.int(u64);
    const max = if (try r.boolean()) try r.int(u64) else null;
    return .{ .min = min, .max = max, .addr_type = addr_type };
}

fn readMem(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const m = try readAuto(alloc, r, store.MemInst);
    errdefer alloc.free(m.data);
    try s.mems.append(alloc, m);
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
        @intFromEnum(ValueTag.funcref) => Value{ .funcref = try r.optAddr() },
        // externref は直列化されない（writeValue が error を返す）ため、
        // snapshot 中に externref が現れたら不正入力とみなす。
        @intFromEnum(ValueTag.externref) => error.InvalidValType,
        @intFromEnum(ValueTag.v128) => blk: {
            const bytes = try r.take(16);
            var v: [16]u8 = undefined;
            @memcpy(&v, bytes);
            break :blk Value{ .v128 = v };
        },
        @intFromEnum(ValueTag.struct_ref) => Value{ .struct_ref = try r.optAddr() },
        @intFromEnum(ValueTag.array_ref) => Value{ .array_ref = try r.optAddr() },
        @intFromEnum(ValueTag.i31) => blk: {
            const raw = try r.int(u32);
            if (raw > 0x7FFFFFFF) return error.InvalidValType;
            break :blk Value{ .i31 = @intCast(raw) };
        },
        @intFromEnum(ValueTag.exnref) => Value{ .exnref = try r.optAddr() },
        else => error.InvalidValType,
    };
}

fn readTable(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const elem_type = try readValType(r);
    const limits = try readLimits(r);
    const kind = try r.byte();
    const len = try r.count();
    switch (kind) {
        0 => {
            const elements = try readSliceN(alloc, r, ?u32, len, readOptAddr);
            errdefer alloc.free(elements);
            try s.tables.append(alloc, .{
                .type = .{ .elem_type = elem_type, .limits = limits },
                .elements = .{ .funcs = elements },
            });
        },
        2 => {
            const elements = try readSliceN(alloc, r, Value, len, readValue);
            errdefer alloc.free(elements);
            try s.tables.append(alloc, .{
                .type = .{ .elem_type = elem_type, .limits = limits },
                .elements = .{ .values = elements },
            });
        },
        // externref テーブルは直列化されない（writeTable が error を返す）。
        else => return error.InvalidValType,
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

fn readStruct(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const st = try readAuto(alloc, r, store.StructInst);
    errdefer alloc.free(st.fields);
    try s.structs.append(alloc, st);
}

fn readArray(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const arr = try readAuto(alloc, r, store.ArrayInst);
    errdefer alloc.free(arr.elements);
    try s.arrays.append(alloc, arr);
}

fn readTag(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    // タグ型 params も関数型と同様、Store 所有の type_arena に読む（借用しない）。
    const params = try readSlice(s.type_arena.allocator(), r, ValType, readValType);
    try s.tags.append(alloc, .{ .type = .{ .params = params } });
}

fn readExn(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const e = try readAuto(alloc, r, store.ExnInst);
    errdefer alloc.free(e.payload);
    try s.exns.append(alloc, e);
}

// ---- Module / Instance / WasiCtx の直列化 ---------------------------------

/// 長さ付きバイト列（文字列・生バイト列の両方に使う）。
fn writeBlob(w: *Writer, b: []const u8) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(b.len));
    try w.bytes(b);
}

fn writeModuleBody(w: *Writer, m: *const Module) std.mem.Allocator.Error!void {
    try writeAutoAlloc(w, Module, m.*);
}

/// Instance の解決済みマッピング・exports・start を書く。
/// エクスポートの name は Module.exports から復元できるため、値のみ書く。
fn writeInstanceBody(w: *Writer, inst: *const Instance) std.mem.Allocator.Error!void {
    try writeAutoAlloc(w, []const u32, inst.funcs);
    try writeAutoAlloc(w, []const u32, inst.mems);
    try writeAutoAlloc(w, []const u32, inst.globals);
    try writeAutoAlloc(w, []const u32, inst.tables);
    try writeAutoAlloc(w, []const u32, inst.tags);
    try writeAutoAlloc(w, []const u32, inst.data);
    try writeAutoAlloc(w, []const u32, inst.elems);

    try w.int(u32, @intCast(inst.exports.len));
    for (inst.exports) |e| try writeAutoAlloc(w, instance.Extern, e.value);
    try w.optAddr(inst.start);
}

fn writeWasiBody(w: *Writer, ctx: *const wasi.WasiCtx) std.mem.Allocator.Error!void {
    try writeAutoAlloc(w, []const []const u8, ctx.args);
    try writeAutoAlloc(w, []const []const u8, ctx.environ);
    try writeBlob(w, ctx.stdout.items);
    try writeBlob(w, ctx.stderr.items);
    try w.optAddr(ctx.exit_code);
    for (ctx.prng.s) |x| try w.int(u64, x);
    // issue 0003/0007: stdin と fd テーブル（preopen はホスト側で再バインド）。
    try writeBlob(w, ctx.stdin.items);
    try w.int(u64, @intCast(ctx.stdin_pos));
    try w.int(u32, @intCast(ctx.fds.items.len));
    for (ctx.fds.items) |entry_opt| {
        if (entry_opt) |entry| {
            switch (entry) {
                .stdio => |s| {
                    try w.byte(0);
                    try w.byte(s);
                },
                .preopen => |pi| {
                    try w.byte(1);
                    try w.int(u32, pi);
                },
                .file => |f| {
                    try w.byte(2);
                    try writeBlob(w, f.path);
                    try w.boolean(f.read_only);
                    try w.boolean(f.writable);
                    try w.int(u64, f.pos);
                    try writeBlob(w, f.data);
                },
            }
        } else {
            try w.byte(3); // closed slot
        }
    }
}

// ---- Module / Instance / WasiCtx の復元 ----------------------------------

/// 長さ付きバイト列を読み、`a` が所有するスライスへ複製する。
fn readBlob(a: std.mem.Allocator, r: *Reader) DeserializeError![]u8 {
    return a.dupe(u8, try r.take(try r.count()));
}

/// u32 の列（count + 要素列）を `a` が所有するスライスとして読む。
fn readU32Slice(a: std.mem.Allocator, r: *Reader) DeserializeError![]u32 {
    return readSlice(a, r, u32, readU32);
}

/// SubType を `a` が所有するスライスとして読む（借用せず複製する）。
fn writeSubType(w: *Writer, st: module.SubType) std.mem.Allocator.Error!void {
    try writeAutoAlloc(w, module.SubType, st);
}

fn readSubTypeOwned(a: std.mem.Allocator, r: *Reader) DeserializeError!module.SubType {
    return readAuto(a, r, module.SubType);
}

/// Module の全スライスを `a`（アリーナ）が所有する形で読む。
fn readModuleBody(a: std.mem.Allocator, r: *Reader) DeserializeError!Module {
    return readAuto(a, r, Module);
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
    const tags = try readU32Slice(alloc, r);
    errdefer alloc.free(tags);
    const data = try readU32Slice(alloc, r);
    errdefer alloc.free(data);
    const elems = try readU32Slice(alloc, r);
    errdefer alloc.free(elems);

    const exports = try alloc.alloc(instance.ExportInst, try r.count());
    errdefer alloc.free(exports);
    if (exports.len != m.exports.len) return error.InvalidMappingLength;
    for (exports, m.exports) |*e, me| {
        e.* = .{ .name = me.name, .value = try readAuto(alloc, r, instance.Extern) };
    }

    const start = if (try r.boolean()) try r.int(u32) else null;

    return .{
        .funcs = funcs,
        .mems = mems,
        .globals = globals,
        .tables = tables,
        .tags = tags,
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
    stdin: []u8,
    stdin_pos: usize,
    fds: []wasi.FdSlot,
};

fn readWasiBody(alloc: std.mem.Allocator, resume_arena: *std.heap.ArenaAllocator, r: *Reader) DeserializeError!WasiData {
    const a = resume_arena.allocator();
    const args = try readAuto(a, r, []const []const u8);
    const environ = try readAuto(a, r, []const []const u8);

    const stdout = try readBlob(alloc, r);
    errdefer alloc.free(stdout);
    const stderr = try readBlob(alloc, r);
    errdefer alloc.free(stderr);

    const exit_code = if (try r.boolean()) try r.int(u32) else null;

    var prng_s: [4]u64 = undefined;
    for (&prng_s) |*x| x.* = try r.int(u64);

    const stdin = try readBlob(alloc, r);
    errdefer alloc.free(stdin);
    const stdin_pos: usize = @intCast(try r.int(u64));
    const fd_count = try r.count();
    const fds = try alloc.alloc(wasi.FdSlot, fd_count);
    errdefer alloc.free(fds);
    var fd_i: usize = 0;
    while (fd_i < fd_count) : (fd_i += 1) {
        const tag = try r.byte();
        switch (tag) {
            0 => {
                const s = try r.byte();
                if (s > 2) return error.InvalidValType;
                fds[fd_i] = .{ .stdio = s };
            },
            1 => {
                fds[fd_i] = .{ .preopen = try r.int(u32) };
            },
            2 => {
                const path = try readBlob(alloc, r);
                errdefer alloc.free(path);
                const ro = try r.boolean();
                const wr = try r.boolean();
                const pos = try r.int(u64);
                const data = try readBlob(alloc, r);
                fds[fd_i] = .{ .file = .{
                    .path = path,
                    .read_only = ro,
                    .writable = wr,
                    .pos = pos,
                    .data = data,
                } };
            },
            3 => fds[fd_i] = .closed,
            else => return error.InvalidValType,
        }
    }

    return .{
        .args = args,
        .environ = environ,
        .stdout = stdout,
        .stderr = stderr,
        .exit_code = exit_code,
        .prng_s = prng_s,
        .stdin = stdin,
        .stdin_pos = stdin_pos,
        .fds = fds,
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
    stdin: []u8,
    stdin_pos: usize,
    fds: []wasi.FdSlot,
    /// issue 0008: ホスト extra（ヘッダの SECTION_HOST_EXTRA）。alloc 所有。
    extra: []u8,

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
        self.alloc.free(self.stdin);
        self.alloc.free(self.extra);
        for (self.fds) |slot| {
            if (slot == .file) self.alloc.free(slot.file.path);
        }
        self.alloc.free(self.fds);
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
    return serializeEngineWithExtra(alloc, s, loaded, ctx, null);
}

/// issue 0008: ホスト extra バイト列をヘッダに埋め込んで直列化する。
pub fn serializeEngineWithExtra(
    alloc: std.mem.Allocator,
    s: *const Store,
    loaded: []const Loaded,
    ctx: *const wasi.WasiCtx,
    extra: ?[]const u8,
) SerializeError![]u8 {
    const header = try buildHeaderWithExtra(alloc, extra);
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
    try checkEngineVersion(parsed.header);
    const extra_src = (try findHostExtra(parsed.header)) orelse "";
    const extra = try alloc.dupe(u8, extra_src);
    errdefer alloc.free(extra);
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
    errdefer alloc.free(wd.stdin);
    errdefer {
        for (wd.fds) |slot| {
            if (slot == .file) alloc.free(slot.file.path);
        }
        alloc.free(wd.fds);
    }
    if (wr.remaining() != 0) return error.TrailingData;

    if (r.remaining() != 0) return error.TrailingData;

    // 相互参照の整合（入力は信用できない）。
    try validateEngine(alloc, &st, loaded.items);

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
        .stdin = wd.stdin,
        .stdin_pos = wd.stdin_pos,
        .fds = wd.fds,
        .extra = extra,
    };
}

/// 復元後の相互参照を検証する（違反は error、panic しない）。
fn validateEngine(alloc: std.mem.Allocator, s: *const Store, loaded: []const Loaded) DeserializeError!void {
    // 各関数のコード参照（wasm: module/func、host: レジストリ添字）と型。
    // FuncInst.type は実行時の引数消費数・結果確保数を決めるため、
    // 宣言された型や host 実装の署名と食い違うとスタック破壊や panic を招く。
    for (s.funcs.items) |f| {
        switch (f.code) {
            .wasm => |c| {
                if (c.module >= loaded.len) return error.InvalidModuleIndex;
                if (c.func >= loaded[c.module].module.funcs.len) return error.InvalidFunctionIndex;
                const origin_m = &loaded[c.module].module;
                const ti = origin_m.funcs[c.func];
                const expected = origin_m.funcType(ti) orelse return error.InvalidTypeIndex;
                if (!f.type.eql(expected)) return error.InvalidValType;
            },
            .host => |h| {
                // 添字はホスト関数レジストリ（WASI 17 関数 + カスタムホスト
                // 関数、最大 255。`Code` を 1 バイトタグ + ペイロードで書くため）。
                // レジストリ本体は snapshot に含まれず、カスタム分は復元側の
                // `Engine.registerHostModule` が同じ順序で再構築する。
                // カスタム分の添字がレジストリ長に収まること・実装型との一致は
                // 実行時に `Interpreter.enterFunction` が検査する。
                if (h > std.math.maxInt(u8)) return error.InvalidHostIndex;
                if (h < enumFieldCount(wasi.Fn)) {
                    const fn_enum: wasi.Fn = @enumFromInt(h);
                    if (!wasi.hostDeclaredTypeCompatible(fn_enum, f.type)) return error.InvalidValType;
                }
            },
        }
    }

    for (loaded, 0..) |*l, loaded_index| {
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

        // 型定義内の型インデックス参照が範囲内。
        try validateModuleTypeIndices(m.types);
        // 宣言されたサブタイプ関係の健全性（循環なし・複合型の互換性）。
        try validateSupertypeGraph(alloc, m.types);
        // インポート・テーブル・グローバル宣言内の型インデックス参照。
        try validateModuleDeclarations(m);

        // マッピング配列長は「インポート数 + 定義数」と一致する。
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
        if (inst.funcs.len != imported_funcs + m.funcs.len) return error.InvalidMappingLength;
        if (inst.mems.len != imported_mems + m.mems.len) return error.InvalidMappingLength;
        if (inst.globals.len != imported_globals + m.globals.len) return error.InvalidMappingLength;
        if (inst.tables.len != imported_tables + m.tables.len) return error.InvalidMappingLength;
        if (inst.tags.len != imported_tags + m.tags.len) return error.InvalidMappingLength;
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
        for (inst.tags) |a| if (a >= s.tags.items.len) return error.InvalidAddress;
        for (inst.data) |a| if (a >= s.datas.items.len) return error.InvalidAddress;
        for (inst.elems) |a| if (a >= s.elems.items.len) return error.InvalidAddress;

        // テーブル要素値がモジュールの宣言した要素型に適合することを確認する。
        var table_i: usize = 0;
        for (m.imports) |imp| {
            switch (imp.desc) {
                .table => |tt| {
                    const addr = inst.tables[table_i];
                    try validateTableInstance(alloc, s, loaded, m.types, tt, s.tables.items[addr], false);
                    table_i += 1;
                },
                else => {},
            }
        }
        for (m.tables) |tt| {
            const addr = inst.tables[table_i];
            try validateTableInstance(alloc, s, loaded, m.types, tt, s.tables.items[addr], true);
            table_i += 1;
        }

        // メモリのマッピング先インスタンス型が宣言と矛盾しない。
        var mem_i: usize = 0;
        for (m.imports) |imp| {
            switch (imp.desc) {
                .mem => |mt| {
                    const addr = inst.mems[mem_i];
                    try validateMappedMem(mt, s.mems.items[addr], false);
                    mem_i += 1;
                },
                else => {},
            }
        }
        for (m.mems) |mt| {
            const addr = inst.mems[mem_i];
            try validateMappedMem(mt, s.mems.items[addr], true);
            mem_i += 1;
        }

        // 関数マッピングが宣言順・宣言型に適合する。
        var map_func_i: usize = 0;
        for (m.imports) |imp| {
            switch (imp.desc) {
                .func => |ti| {
                    const expected = m.funcType(ti) orelse return error.InvalidTypeIndex;
                    const fi = s.funcs.items[inst.funcs[map_func_i]];
                    const origin_types: []const module.SubType = switch (fi.code) {
                        .wasm => |c| loaded[c.module].module.types,
                        .host => m.types,
                    };
                    if (!try funcTypesEquivalentAcross(alloc, origin_types, fi.type, m.types, expected)) return error.InvalidValType;
                    map_func_i += 1;
                },
                else => {},
            }
        }
        for (m.funcs, 0..) |ti, def_i| {
            const expected = m.funcType(ti) orelse return error.InvalidTypeIndex;
            const fi = s.funcs.items[inst.funcs[map_func_i]];
            switch (fi.code) {
                .wasm => |c| {
                    if (c.module != @as(u32, @intCast(loaded_index)) or c.func != @as(u32, @intCast(def_i))) return error.InvalidFunctionIndex;
                },
                .host => return error.InvalidFunctionIndex,
            }
            if (!fi.type.eql(expected)) return error.InvalidValType;
            map_func_i += 1;
        }

        // グローバルマッピングの可変性が宣言と一致する。
        var map_global_i: usize = 0;
        for (m.imports) |imp| {
            switch (imp.desc) {
                .global => |gt| {
                    const g = s.globals.items[inst.globals[map_global_i]];
                    if (g.mutable != gt.mutable) return error.InvalidValType;
                    map_global_i += 1;
                },
                else => {},
            }
        }
        for (m.globals) |gdecl| {
            const g = s.globals.items[inst.globals[map_global_i]];
            if (g.mutable != gdecl.type.mutable) return error.InvalidValType;
            map_global_i += 1;
        }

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

    // テーブル要素の関数アドレスが範囲内（externref テーブルは直列化対象外）。
    for (s.tables.items) |t| {
        switch (t.elements) {
            .funcs => |es| for (es) |maybe_addr| {
                if (maybe_addr) |a| if (a >= s.funcs.items.len) return error.InvalidAddress;
            },
            .values => |es| for (es) |v| try validateValue(s, v),
            .externs => {},
        }
    }

    // グローバルの funcref 値の関数アドレスが範囲内（externref はポインタであり直列化対象外）。
    for (s.globals.items) |g| {
        try validateValue(s, g.value);
    }

    // GC ヒープの参照先と型が範囲内。
    for (s.structs.items) |st| try validateHeapType(s, loaded, st.module_idx, st.type_idx, .struct_);
    for (s.arrays.items) |arr| try validateHeapType(s, loaded, arr.module_idx, arr.type_idx, .array);

    // ヒープオブジェクトの格納値が宣言型（フィールド数・ストレージ型）に適合する。
    for (s.structs.items) |obj| {
        const types = loaded[obj.module_idx].module.types;
        const fields = switch (types[obj.type_idx].composite) {
            .struct_ => |st| st.fields,
            else => unreachable,
        };
        if (obj.fields.len != fields.len) return error.InvalidValType;
        for (obj.fields, fields) |fv, fdecl| {
            try validateValue(s, fv);
            try validateStorageValue(alloc, s, loaded, types, fdecl.storage, fv);
        }
    }
    for (s.arrays.items) |obj| {
        const types = loaded[obj.module_idx].module.types;
        const field = switch (types[obj.type_idx].composite) {
            .array => |arr| arr.field,
            else => unreachable,
        };
        for (obj.elements) |ev| {
            try validateValue(s, ev);
            try validateStorageValue(alloc, s, loaded, types, field.storage, ev);
        }
    }

    // グローバル値がモジュールの宣言型に適合する（インポートは宣言順に並ぶ）。
    for (loaded) |l| {
        var gi: usize = 0;
        for (l.module.imports) |imp| {
            switch (imp.desc) {
                .global => |gt| {
                    const gv = s.globals.items[l.instance.globals[gi]].value;
                    try validateValueForValType(alloc, s, loaded, l.module.types, gt.val_type, gv);
                    gi += 1;
                },
                else => {},
            }
        }
        for (l.module.globals) |g| {
            const gv = s.globals.items[l.instance.globals[gi]].value;
            try validateValueForValType(alloc, s, loaded, l.module.types, g.type.val_type, gv);
            gi += 1;
        }
    }

    // クロスモジュールのインポート元の型（テーブル要素型・グローバル型）が
    // インポート宣言と型空間を跨いで一致することを確認する。
    try validateImportedGlobalAndTableTypes(alloc, loaded);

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
        .tag => |a| if (a >= s.tags.items.len) return error.InvalidAddress,
    }
}

fn validateValue(s: *const Store, v: Value) DeserializeError!void {
    switch (v) {
        .funcref => |maybe_addr| if (maybe_addr) |a| {
            if (a >= s.funcs.items.len) return error.InvalidAddress;
        },
        .struct_ref => |maybe_addr| if (maybe_addr) |a| {
            if (a >= s.structs.items.len) return error.InvalidAddress;
        },
        .array_ref => |maybe_addr| if (maybe_addr) |a| {
            if (a >= s.arrays.items.len) return error.InvalidAddress;
        },
        .exnref => |maybe_addr| if (maybe_addr) |a| {
            if (a >= s.exns.items.len) return error.InvalidAddress;
        },
        .externref => return error.InvalidValType,
        .i31 => {},
        else => {},
    }
}

fn validateHeapTypeIndex(types: []const module.SubType, ht: HeapType) DeserializeError!void {
    switch (ht) {
        .type_idx => |ti| if (ti >= types.len) return error.InvalidTypeIndex,
        else => {},
    }
}

fn validateValTypeIndices(types: []const module.SubType, vt: ValType) DeserializeError!void {
    switch (vt) {
        .ref => |rt| try validateHeapTypeIndex(types, rt.heap_type),
        else => {},
    }
}

fn validateStorageIndices(types: []const module.SubType, storage: module.StorageType) DeserializeError!void {
    switch (storage) {
        .i8, .i16 => {},
        .val => |vt| try validateValTypeIndices(types, vt),
    }
}

fn validateModuleTypeIndices(types: []const module.SubType) DeserializeError!void {
    for (types) |t| {
        for (t.supertypes) |sup| {
            if (sup >= types.len) return error.InvalidTypeIndex;
        }
        switch (t.composite) {
            .func => |ft| {
                for (ft.params) |vt| try validateValTypeIndices(types, vt);
                for (ft.results) |vt| try validateValTypeIndices(types, vt);
            },
            .struct_ => |st| {
                for (st.fields) |f| try validateStorageIndices(types, f.storage);
            },
            .array => |ar| try validateStorageIndices(types, ar.field.storage),
        }
    }
}

fn validateModuleDeclarations(m: *const Module) DeserializeError!void {
    for (m.imports) |imp| {
        switch (imp.desc) {
            .func => |ti| {
                if (ti >= m.types.len) return error.InvalidTypeIndex;
                if (!m.types[ti].isFunc()) return error.InvalidTypeIndex;
            },
            .table => |tt| try validateValTypeIndices(m.types, tt.elem_type),
            .global => |gt| try validateValTypeIndices(m.types, gt.val_type),
            .mem => {},
            .tag => |ti| {
                if (ti >= m.types.len) return error.InvalidTypeIndex;
                if (!m.types[ti].isFunc()) return error.InvalidTypeIndex;
            },
        }
    }
    for (m.tables) |tt| try validateValTypeIndices(m.types, tt.elem_type);
    for (m.globals) |g| try validateValTypeIndices(m.types, g.type.val_type);
}

const TableElementKind = enum { funcs, externs, values };

fn tableElementKind(types: []const module.SubType, elem_type: ValType) DeserializeError!TableElementKind {
    return switch (elem_type) {
        .ref => |rt| switch (rt.heap_type) {
            .extern_, .noextern => .externs,
            .func, .nofunc => .funcs,
            .type_idx => |ti| blk: {
                if (ti >= types.len) return error.InvalidTypeIndex;
                break :blk if (std.meta.activeTag(types[ti].composite) == .func) .funcs else .values;
            },
            else => .values,
        },
        else => return error.InvalidValType,
    };
}

fn funcTypesEquivalentAcross(
    alloc: std.mem.Allocator,
    a_types: []const module.SubType,
    a: module.FuncType,
    b_types: []const module.SubType,
    b: module.FuncType,
) DeserializeError!bool {
    if (!try module.funcTypeSubtypeAcross(alloc, a_types, a, b_types, b)) return false;
    if (!try module.funcTypeSubtypeAcross(alloc, b_types, b, a_types, a)) return false;
    return true;
}

fn valTypesEquivalentAcross(
    alloc: std.mem.Allocator,
    a_types: []const module.SubType,
    a: ValType,
    b_types: []const module.SubType,
    b: ValType,
) DeserializeError!bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .ref => |ra| blk: {
            const rb = b.ref;
            if (ra.nullable != rb.nullable) break :blk false;
            if (!try module.heapTypeSubtypeAcross(alloc, a_types, ra.heap_type, b_types, rb.heap_type)) break :blk false;
            break :blk try module.heapTypeSubtypeAcross(alloc, b_types, rb.heap_type, a_types, ra.heap_type);
        },
        else => a.eql(b),
    };
}

const TableOrigin = struct { module_idx: usize, tt: module.TableType };
const GlobalOrigin = struct { module_idx: usize, gt: module.GlobalType };

fn findDefinedTableOrigin(loaded: []const Loaded, addr: u32) ?TableOrigin {
    for (loaded, 0..) |l, mi| {
        var imported: usize = 0;
        for (l.module.imports) |imp| switch (imp.desc) {
            .table => imported += 1,
            else => {},
        };
        if (l.instance.tables.len != imported + l.module.tables.len) continue;
        for (l.module.tables, 0..) |tt, k| {
            if (l.instance.tables[imported + k] == addr) return .{ .module_idx = mi, .tt = tt };
        }
    }
    return null;
}

fn findDefinedGlobalOrigin(loaded: []const Loaded, addr: u32) ?GlobalOrigin {
    for (loaded, 0..) |l, mi| {
        var imported: usize = 0;
        for (l.module.imports) |imp| switch (imp.desc) {
            .global => imported += 1,
            else => {},
        };
        if (l.instance.globals.len != imported + l.module.globals.len) continue;
        for (l.module.globals, 0..) |g, k| {
            if (l.instance.globals[imported + k] == addr) return .{ .module_idx = mi, .gt = g.type };
        }
    }
    return null;
}

/// インポートしたテーブル/グローバルの型を、その Store オブジェクトを定義した
/// モジュールの型空間と比較する。どちらも型空間が異なり得るため、型インデックスを
/// 直接比較せず、双方向のサブタイプ（等価性）で判定する。
fn validateImportedGlobalAndTableTypes(alloc: std.mem.Allocator, loaded: []const Loaded) DeserializeError!void {
    for (loaded) |l| {
        var ti: usize = 0;
        for (l.module.imports) |imp| {
            switch (imp.desc) {
                .table => |tt| {
                    const addr = l.instance.tables[ti];
                    ti += 1;
                    const origin = findDefinedTableOrigin(loaded, addr) orelse return error.InvalidValType;
                    const origin_types = loaded[origin.module_idx].module.types;
                    if (!try valTypesEquivalentAcross(alloc, origin_types, origin.tt.elem_type, l.module.types, tt.elem_type)) return error.InvalidValType;
                },
                else => {},
            }
        }
        var gi: usize = 0;
        for (l.module.imports) |imp| {
            switch (imp.desc) {
                .global => |gt| {
                    const addr = l.instance.globals[gi];
                    gi += 1;
                    const origin = findDefinedGlobalOrigin(loaded, addr) orelse return error.InvalidValType;
                    if (origin.gt.mutable != gt.mutable) return error.InvalidValType;
                    const origin_types = loaded[origin.module_idx].module.types;
                    if (!try valTypesEquivalentAcross(alloc, origin_types, origin.gt.val_type, l.module.types, gt.val_type)) return error.InvalidValType;
                },
                else => {},
            }
        }
    }
}

fn limitsMaxEqual(a: ?u64, b: ?u64) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

/// マッピング先メモリの型（アドレス幅・宣言サイズ上限）がモジュール宣言と
/// 矛盾しないか。実行時は Store 側の addr_type でアドレスを pop するため、
/// ここが食い違うと値型の取り違えで panic する。
fn validateMappedMem(declared: module.MemType, actual: store.MemInst, is_defined: bool) DeserializeError!void {
    if (actual.type.limits.addr_type != declared.limits.addr_type) return error.InvalidValType;
    if (is_defined) {
        if (actual.type.limits.min != declared.limits.min) return error.InvalidAddress;
        if (!limitsMaxEqual(actual.type.limits.max, declared.limits.max)) return error.InvalidAddress;
    } else {
        if (actual.type.limits.min < declared.limits.min) return error.InvalidValType;
        if (declared.limits.max) |dmax| {
            const amax = actual.type.limits.max orelse return error.InvalidValType;
            if (amax > dmax) return error.InvalidValType;
        }
    }
    if (actual.data.len % store.PAGE_SIZE != 0) return error.InvalidAddress;
    const pages: u64 = @intCast(actual.data.len / store.PAGE_SIZE);
    if (pages < declared.limits.min) return error.InvalidAddress;
    if (declared.limits.max) |dmax| {
        if (pages > dmax) return error.InvalidAddress;
    }
}

fn validateTableInstance(
    alloc: std.mem.Allocator,
    s: *const Store,
    loaded: []const Loaded,
    types: []const module.SubType,
    declared: module.TableType,
    t: store.TableInst,
    is_defined: bool,
) DeserializeError!void {
    if (t.type.limits.addr_type != declared.limits.addr_type) return error.InvalidValType;
    if (is_defined) {
        if (!t.type.elem_type.eql(declared.elem_type)) return error.InvalidValType;
        if (t.type.limits.min != declared.limits.min) return error.InvalidValType;
        if (!limitsMaxEqual(t.type.limits.max, declared.limits.max)) return error.InvalidValType;
    } else {
        if (t.type.limits.min < declared.limits.min) return error.InvalidValType;
        if (declared.limits.max) |dmax| {
            const tmax = t.type.limits.max orelse return error.InvalidValType;
            if (tmax > dmax) return error.InvalidValType;
        }
    }
    const tlen: u64 = @intCast(t.len());
    if (tlen < declared.limits.min) return error.InvalidAddress;
    if (declared.limits.max) |dmax| {
        if (tlen > dmax) return error.InvalidAddress;
    }
    if (tlen < t.type.limits.min) return error.InvalidAddress;
    if (t.type.limits.max) |tmax| {
        if (tlen > tmax) return error.InvalidAddress;
    }
    const expected = try tableElementKind(types, declared.elem_type);
    const actual: TableElementKind = switch (t.elements) {
        .funcs => .funcs,
        .externs => .externs,
        .values => .values,
    };
    if (expected != actual) return error.InvalidValType;
    switch (expected) {
        // externref テーブルは snapshot に直列化されない。
        .externs => return error.InvalidValType,
        .funcs => switch (t.elements) {
            .funcs => |es| for (es) |maybe_addr| {
                const v = Value{ .funcref = maybe_addr };
                try validateValueForValType(alloc, s, loaded, types, declared.elem_type, v);
            },
            else => unreachable,
        },
        .values => switch (t.elements) {
            .values => |vs| for (vs) |v| {
                try validateValueForValType(alloc, s, loaded, types, declared.elem_type, v);
            },
            else => unreachable,
        },
    }
}

fn validateSupertypeGraph(alloc: std.mem.Allocator, types: []const module.SubType) DeserializeError!void {
    for (types, 0..) |t, i| {
        for (t.supertypes) |sup| {
            if (sup >= types.len) return error.InvalidTypeIndex;
            // スーパータイプは自分より前に宣言された型でなければならない。
            if (sup >= i) return error.InvalidSubtype;
        }
    }
    try checkSupertypeCycles(alloc, types);
    for (types) |t| {
        for (t.supertypes) |sup| {
            const sup_t = types[sup];
            if (sup_t.final) return error.InvalidSubtype;
            if (!try compositeDirectSubtype(alloc, types, t.composite, sup_t.composite)) return error.InvalidSubtype;
        }
    }
}

fn checkSupertypeCycles(alloc: std.mem.Allocator, types: []const module.SubType) DeserializeError!void {
    const state = try alloc.alloc(u8, types.len);
    defer alloc.free(state);
    @memset(state, 0);
    const Frame = struct { idx: usize, next: usize };
    const stack = try alloc.alloc(Frame, types.len);
    defer alloc.free(stack);
    for (0..types.len) |start| {
        if (state[start] != 0) continue;
        var sp: usize = 0;
        stack[sp] = .{ .idx = start, .next = 0 };
        sp += 1;
        state[start] = 1;
        while (sp > 0) {
            const top = &stack[sp - 1];
            const sups = types[top.idx].supertypes;
            if (top.next < sups.len) {
                const sup = sups[top.next];
                top.next += 1;
                if (sup >= types.len) return error.InvalidTypeIndex;
                if (state[sup] == 1) return error.InvalidSubtype;
                if (state[sup] == 0) {
                    state[sup] = 1;
                    stack[sp] = .{ .idx = sup, .next = 0 };
                    sp += 1;
                }
            } else {
                state[top.idx] = 2;
                sp -= 1;
            }
        }
    }
}

fn storageDirectSubtype(alloc: std.mem.Allocator, types: []const module.SubType, sub: module.StorageType, sup: module.StorageType) DeserializeError!bool {
    if (std.meta.activeTag(sub) != std.meta.activeTag(sup)) return false;
    return switch (sup) {
        .i8, .i16 => true,
        .val => |sup_v| module.valTypeSubtype(alloc, types, sub.val, sup_v),
    };
}

fn storageDirectEqual(alloc: std.mem.Allocator, types: []const module.SubType, a: module.StorageType, b: module.StorageType) DeserializeError!bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .i8, .i16 => true,
        .val => |av| blk: {
            if (!try module.valTypeSubtype(alloc, types, av, b.val)) break :blk false;
            break :blk try module.valTypeSubtype(alloc, types, b.val, av);
        },
    };
}

fn fieldDirectSubtype(alloc: std.mem.Allocator, types: []const module.SubType, sub: module.FieldType, sup: module.FieldType) DeserializeError!bool {
    if (sub.mutable != sup.mutable) return false;
    if (sub.mutable) return storageDirectEqual(alloc, types, sub.storage, sup.storage);
    return storageDirectSubtype(alloc, types, sub.storage, sup.storage);
}

fn compositeDirectSubtype(alloc: std.mem.Allocator, types: []const module.SubType, sub: module.CompositeType, sup: module.CompositeType) DeserializeError!bool {
    if (std.meta.activeTag(sub) != std.meta.activeTag(sup)) return false;
    switch (sup) {
        .func => |base_f| {
            const sub_f = sub.func;
            if (sub_f.params.len != base_f.params.len or sub_f.results.len != base_f.results.len) return false;
            for (base_f.params, sub_f.params) |p_sup, p_sub| {
                if (!try module.valTypeSubtype(alloc, types, p_sup, p_sub)) return false;
            }
            for (sub_f.results, base_f.results) |r_sub, r_sup| {
                if (!try module.valTypeSubtype(alloc, types, r_sub, r_sup)) return false;
            }
            return true;
        },
        .struct_ => |base_s| {
            const sub_s = sub.struct_;
            if (sub_s.fields.len < base_s.fields.len) return false;
            for (0..base_s.fields.len) |i| {
                if (!try fieldDirectSubtype(alloc, types, sub_s.fields[i], base_s.fields[i])) return false;
            }
            return true;
        },
        .array => |base_a| return fieldDirectSubtype(alloc, types, sub.array.field, base_a.field),
    }
}

fn isNullRefValue(v: Value) bool {
    return switch (v) {
        .funcref => |a| a == null,
        .externref => |p| p == null,
        .struct_ref => |a| a == null,
        .array_ref => |a| a == null,
        else => false,
    };
}

fn validateValueForValType(
    alloc: std.mem.Allocator,
    s: *const Store,
    loaded: []const Loaded,
    types: []const module.SubType,
    vt: ValType,
    v: Value,
) DeserializeError!void {
    switch (vt) {
        .i32 => if (std.meta.activeTag(v) != .i32) return error.InvalidValType,
        .i64 => if (std.meta.activeTag(v) != .i64) return error.InvalidValType,
        .f32 => if (std.meta.activeTag(v) != .f32) return error.InvalidValType,
        .f64 => if (std.meta.activeTag(v) != .f64) return error.InvalidValType,
        .v128 => if (std.meta.activeTag(v) != .v128) return error.InvalidValType,
        .ref => |rt| {
            try validateHeapTypeIndex(types, rt.heap_type);
            if (isNullRefValue(v)) {
                if (!rt.nullable) return error.InvalidValType;
                return;
            }
            switch (v) {
                .funcref => |maybe_addr| {
                    const a = maybe_addr orelse return error.InvalidValType;
                    if (a >= s.funcs.items.len) return error.InvalidAddress;
                    switch (rt.heap_type) {
                        .func => {},
                        .type_idx => |ti| {
                            const decl = types[ti];
                            const ft = switch (decl.composite) {
                                .func => |f| f,
                                else => return error.InvalidValType,
                            };
                            const f = s.funcs.items[a];
                            const callee_types: []const module.SubType = switch (f.code) {
                                .wasm => |c| if (c.module < loaded.len) loaded[c.module].module.types else return error.InvalidModuleIndex,
                                .host => types,
                            };
                            if (!try module.funcTypeSubtypeAcross(alloc, callee_types, f.type, types, ft)) {
                                return error.InvalidValType;
                            }
                        },
                        else => return error.InvalidValType,
                    }
                },
                .struct_ref => |maybe_addr| {
                    const a = maybe_addr orelse return error.InvalidValType;
                    if (a >= s.structs.items.len) return error.InvalidAddress;
                    const obj = s.structs.items[a];
                    if (obj.module_idx >= loaded.len) return error.InvalidModuleIndex;
                    const obj_types = loaded[obj.module_idx].module.types;
                    if (obj.type_idx >= obj_types.len) return error.InvalidTypeIndex;
                    if (std.meta.activeTag(obj_types[obj.type_idx].composite) != .struct_) return error.InvalidTypeIndex;
                    const obj_ht = HeapType{ .type_idx = obj.type_idx };
                    if (!try module.heapTypeSubtypeAcross(alloc, obj_types, obj_ht, types, rt.heap_type)) {
                        return error.InvalidValType;
                    }
                },
                .array_ref => |maybe_addr| {
                    const a = maybe_addr orelse return error.InvalidValType;
                    if (a >= s.arrays.items.len) return error.InvalidAddress;
                    const obj = s.arrays.items[a];
                    if (obj.module_idx >= loaded.len) return error.InvalidModuleIndex;
                    const obj_types = loaded[obj.module_idx].module.types;
                    if (obj.type_idx >= obj_types.len) return error.InvalidTypeIndex;
                    if (std.meta.activeTag(obj_types[obj.type_idx].composite) != .array) return error.InvalidTypeIndex;
                    const obj_ht = HeapType{ .type_idx = obj.type_idx };
                    if (!try module.heapTypeSubtypeAcross(alloc, obj_types, obj_ht, types, rt.heap_type)) {
                        return error.InvalidValType;
                    }
                },
                .i31 => {
                    if (!try module.heapTypeSubtypeAcross(alloc, types, .i31, types, rt.heap_type)) {
                        return error.InvalidValType;
                    }
                },
                else => return error.InvalidValType,
            }
        },
    }
}

fn validateStorageValue(
    alloc: std.mem.Allocator,
    s: *const Store,
    loaded: []const Loaded,
    types: []const module.SubType,
    storage: module.StorageType,
    v: Value,
) DeserializeError!void {
    switch (storage) {
        .i8 => switch (v) {
            .i32 => |x| if (x < 0 or x > 0xFF) return error.InvalidValType,
            else => return error.InvalidValType,
        },
        .i16 => switch (v) {
            .i32 => |x| if (x < 0 or x > 0xFFFF) return error.InvalidValType,
            else => return error.InvalidValType,
        },
        .val => |vt| try validateValueForValType(alloc, s, loaded, types, vt, v),
    }
}

fn validateHeapType(
    s: *const Store,
    loaded: []const Loaded,
    module_idx: u32,
    type_idx: u32,
    comptime tag: std.meta.Tag(module.CompositeType),
) DeserializeError!void {
    _ = s;
    if (module_idx >= loaded.len) return error.InvalidModuleIndex;
    const types = loaded[module_idx].module.types;
    if (type_idx >= types.len) return error.InvalidTypeIndex;
    if (std.meta.activeTag(types[type_idx].composite) != tag) return error.InvalidTypeIndex;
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

test "serialized store bytes match snapshot format" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{.i32}, .results = &.{.i64} }, .code = .{ .wasm = .{ .module = 0, .func = 3 } } });
    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .host = 2 } });
    _ = try s.allocateMem(.{ .limits = .{ .min = 0, .max = 2 } });
    _ = try s.allocateGlobal(.{ .value = .{ .i32 = -7 }, .mutable = true });
    _ = try s.allocateGlobal(.{ .value = .{ .f32 = 1.5 }, .mutable = false });
    const t = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 2, .max = null } });
    s.table(t).elements.funcs[0] = 0;
    _ = try s.allocateData("hi", true);
    _ = try s.allocateElem(&.{0}, false);
    const fields = [_]Value{ .{ .i32 = 7 }, .{ .i31 = 42 } };
    _ = try s.allocateStruct(0, 1, &fields);
    const elements = [_]Value{ .{ .struct_ref = 0 }, .{ .funcref = null } };
    _ = try s.allocateArray(0, 2, &elements);
    const tag = try s.allocateTag(.{ .type = .{ .params = &.{ .i32, ValType.funcref } } });
    _ = try s.allocateExn(tag, &.{ .{ .i32 = 9 }, .{ .funcref = 1 } });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);
    const payload = (try parseSnapshot(bytes)).payload;

    // format_version 8 の payload バイト列。直列化の共通化リファクタで
    // バイト列が変わっていないことを固定する回帰テスト。engine_version 等の
    // ヘッダは可変なので payload のみを比較する。
    const expected = [_]u8{
        0x02, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
        0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x03, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x02, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0xf9, 0xff, 0xff, 0xff, 0x01,
        0x02, 0x00, 0x00, 0xc0, 0x3f, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x04, 0x00,
        0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x02, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x02, 0x00, 0x00, 0x00, 0x68,
        0x69, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x07, 0x00, 0x00, 0x00, 0x09,
        0x2a, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, 0x02, 0x00,
        0x00, 0x00, 0x07, 0x01, 0x00, 0x00,
        0x00, 0x00, 0x04, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x04, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x02, 0x00,
        0x00, 0x00, 0x00, 0x09, 0x00, 0x00,
        0x00, 0x04, 0x01, 0x01, 0x00, 0x00,
        0x00,
    };
    try testing.expectEqualSlices(u8, &expected, payload);
}

test "roundtrip store preserves tags and exns" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const tag0 = try s.allocateTag(.{ .type = .{ .params = &.{ .i32, .i64 } } });
    const tag1 = try s.allocateTag(.{ .type = .{ .params = &.{} } });

    _ = try s.allocateExn(tag0, &.{ .{ .i32 = 42 }, .{ .i64 = -7 } });
    _ = try s.allocateExn(tag1, &.{});

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqual(s.tags.items.len, d.tags.items.len);
    try testing.expect(s.tags.items[0].type.eql(d.tags.items[0].type));
    try testing.expect(s.tags.items[1].type.eql(d.tags.items[1].type));

    try testing.expectEqual(s.exns.items.len, d.exns.items.len);
    try testing.expectEqual(s.exns.items[0].tag, d.exns.items[0].tag);
    try testing.expectEqual(s.exns.items[1].tag, d.exns.items[1].tag);
    for (s.exns.items[0].payload, d.exns.items[0].payload) |sv, dv| {
        try testing.expect(sv.eql(dv));
    }
    try testing.expectEqual(@as(usize, 0), d.exns.items[1].payload.len);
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
    // 空の store body（10 リストとも長さ 0）+ 余分な 1 バイト。
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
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

    // 空の Store（10 リストとも長さ 0）。
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(testing.allocator);
    var pw = Writer{ .alloc = testing.allocator, .list = &payload };
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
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

test "roundtrip store preserves GC table values" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const fields = [_]Value{.{ .i32 = 7 }};
    const struct_addr = try s.allocateStruct(0, 0, &fields);
    const module_types = [_]module.SubType{.{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } }};
    const table_type = module.TableType{
        .elem_type = .{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } },
        .limits = .{ .min = 2, .max = null },
    };
    const t = try s.allocateTableInModule(table_type, &module_types);
    s.table(t).elements.values[0] = .{ .struct_ref = struct_addr };

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);
    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expect(d.tables.items[0].elements == .values);
    try testing.expectEqual(@as(usize, 2), d.tables.items[0].elements.values.len);
    try testing.expectEqual(Value{ .struct_ref = struct_addr }, d.tables.items[0].elements.values[0]);
    try testing.expectEqual(Value{ .funcref = null }, d.tables.items[0].elements.values[1]);
    try testing.expectEqual(Value{ .i32 = 7 }, d.structs.items[0].fields[0]);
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
    var r = Reader{ .bytes = &.{11} };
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

test "readAuto rejects invalid reflected tags" {
    var r_import = Reader{ .bytes = &.{5} };
    try testing.expectError(error.InvalidImportTag, readAuto(testing.allocator, &r_import, module.ImportDesc));
    var r_export = Reader{ .bytes = &.{5} };
    try testing.expectError(error.InvalidExportTag, readAuto(testing.allocator, &r_export, module.ExportDesc));
    var r_extern = Reader{ .bytes = &.{5} };
    try testing.expectError(error.InvalidExternTag, readAuto(testing.allocator, &r_extern, instance.Extern));
    var r_code = Reader{ .bytes = &.{2} };
    try testing.expectError(error.InvalidCodeTag, readAuto(testing.allocator, &r_code, store.Code));
    var r_seg = Reader{ .bytes = &.{3} };
    try testing.expectError(error.InvalidValType, readAuto(testing.allocator, &r_seg, module.SegMode));
    var r_storage = Reader{ .bytes = &.{3} };
    try testing.expectError(error.InvalidValType, readAuto(testing.allocator, &r_storage, module.StorageType));
    var r_composite = Reader{ .bytes = &.{3} };
    try testing.expectError(error.InvalidValType, readAuto(testing.allocator, &r_composite, module.CompositeType));
    var r_elem = Reader{ .bytes = &.{2} };
    try testing.expectError(error.InvalidValType, readAuto(testing.allocator, &r_elem, module.Elem.Init));
}

/// テスト用に「func×2（wasm 1 + host 1）・mem・global・table」を持つ Store と、
/// それらを参照する Module + Instance を組み立てる。
/// Module のスライスはアリーナ、Instance の配列は `alloc` が所有する。
fn buildStoreAndLoaded(alloc: std.mem.Allocator) !struct { store: Store, loaded: Loaded } {
    var s = Store.init(alloc);
    errdefer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    _ = try s.allocateFunc(.{ .type = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, .code = .{ .host = 0 } });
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
        .tags = &.{},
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
    try validateEngine(testing.allocator, &sample.store, &loaded);

    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 1, .func = 0 } };
    try testing.expectError(error.InvalidModuleIndex, validateEngine(testing.allocator, &sample.store, &loaded));

    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 0, .func = 1 } };
    try testing.expectError(error.InvalidFunctionIndex, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 0, .func = 0 } };

    sample.store.funcs.items[1].code = .{ .host = std.math.maxInt(u32) };
    try testing.expectError(error.InvalidHostIndex, validateEngine(testing.allocator, &sample.store, &loaded));
}

test "validateEngine accepts custom host indices and checks wasi host types" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    const loaded = [_]Loaded{sample.loaded};
    const wasi_count = enumFieldCount(wasi.Fn);

    // カスタムホスト関数の添字（WASI 17 関数の後ろ）は Code の 1 バイト制約
    // （255 以下）にあれば有効。実装の型は snapshot に含まれないため、
    // 範囲（0..255）だけを検証する。
    sample.store.funcs.items[1].code = .{ .host = @intCast(wasi_count) };
    try validateEngine(alloc, &sample.store, &loaded);
    sample.store.funcs.items[1].code = .{ .host = std.math.maxInt(u8) };
    try validateEngine(alloc, &sample.store, &loaded);
    sample.store.funcs.items[1].code = .{ .host = std.math.maxInt(u8) + 1 };
    try testing.expectError(error.InvalidHostIndex, validateEngine(alloc, &sample.store, &loaded));

    // WASI 添字の範囲内なら、宣言型が実装署名と両立しない場合は拒否する。
    sample.store.funcs.items[1].type = .{ .params = &.{}, .results = &.{} };
    sample.store.funcs.items[1].code = .{ .host = @intFromEnum(wasi.Fn.args_get) };
    try testing.expectError(error.InvalidValType, validateEngine(alloc, &sample.store, &loaded));
}

test "validateEngine rejects values that violate declared storage and global types" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};
    const a = sample.loaded.arena.allocator();
    const types = try a.alloc(module.SubType, 3);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    types[1] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };
    types[2] = .{ .composite = .{ .array = .{ .field = .{ .storage = .i8, .mutable = true } } } };
    loaded[0].module.types = types;

    const fields = [_]Value{.{ .i32 = 5 }};
    const s_addr = try sample.store.allocateStruct(0, 1, &fields);
    const elems = [_]Value{.{ .i32 = 200 }};
    _ = try sample.store.allocateArray(0, 2, &elems);
    try validateEngine(testing.allocator, &sample.store, &loaded);

    // struct フィールドの型不一致。
    sample.store.structs.items[s_addr].fields[0] = .{ .i64 = 5 };
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.structs.items[s_addr].fields[0] = .{ .i32 = 5 };

    // array の i8 フィールド範囲外。
    sample.store.arrays.items[0].elements[0] = .{ .i32 = 300 };
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.arrays.items[0].elements[0] = .{ .i32 = 200 };

    // グローバル値の宣言型不一致。
    sample.store.globals.items[0].value = .{ .i64 = 1 };
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
}

test "validateEngine rejects table values that violate declared element types" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};
    const a = sample.loaded.arena.allocator();
    const types = try a.alloc(module.SubType, 3);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    types[1] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };
    types[2] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i64 }, .mutable = false }} } } };
    loaded[0].module.types = types;

    const table_type = module.TableType{
        .elem_type = .{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } },
        .limits = .{ .min = 1, .max = null },
    };
    const declared_tables = try a.alloc(module.TableType, 1);
    declared_tables[0] = table_type;
    loaded[0].module.tables = declared_tables;
    const table_addr = try sample.store.allocateTableInModule(table_type, types);
    const new_tables = try alloc.alloc(u32, 1);
    new_tables[0] = table_addr;
    alloc.free(sample.loaded.instance.tables);
    sample.loaded.instance.tables = new_tables;
    loaded[0].instance.tables = new_tables;

    try validateEngine(alloc, &sample.store, &loaded);

    // 宣言型 S0 (struct i32) のテーブルに S1 (struct i64) の参照を入れる。
    const fields = [_]Value{.{ .i64 = 5 }};
    const s1 = try sample.store.allocateStruct(0, 2, &fields);
    sample.store.tables.items[table_addr].elements.values[0] = .{ .struct_ref = s1 };
    try testing.expectError(error.InvalidValType, validateEngine(alloc, &sample.store, &loaded));
}

test "validateEngine rejects invalid subtype declarations" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};
    const a = sample.loaded.arena.allocator();
    const types = try a.alloc(module.SubType, 3);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    types[1] = .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };
    // 自己スーパータイプ（循環）。
    types[2] = .{ .final = false, .supertypes = &.{2}, .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };
    loaded[0].module.types = types;
    try testing.expectError(error.InvalidSubtype, validateEngine(alloc, &sample.store, &loaded));

    // フィールド型が合わないスーパータイプ宣言。
    types[2] = .{ .final = true, .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i64 }, .mutable = false }} } } };
    try testing.expectError(error.InvalidSubtype, validateEngine(alloc, &sample.store, &loaded));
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
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.start = null;

    // マッピング配列長の不一致（funcs を空に）。
    const orig_funcs = loaded[0].instance.funcs;
    loaded[0].instance.funcs = &.{};
    try testing.expectError(error.InvalidMappingLength, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.funcs = orig_funcs;

    // 定義関数の型インデックスが範囲外。
    loaded[0].module.funcs = &[_]u32{1};
    try testing.expectError(error.InvalidTypeIndex, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].module.funcs = &[_]u32{0};

    // bodies と funcs の個数不一致。
    loaded[0].module.bodies = &.{};
    try testing.expectError(error.InvalidBodiesCount, validateEngine(testing.allocator, &sample.store, &loaded));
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
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.funcs = &[_]u32{0};

    loaded[0].instance.mems = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.mems = &[_]u32{0};

    loaded[0].instance.globals = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.globals = &[_]u32{0};

    loaded[0].instance.tables = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].instance.tables = &[_]u32{0};

    // テーブル要素の関数アドレスが範囲外。
    sample.store.tables.items[0].elements.funcs[0] = std.math.maxInt(u32);
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.tables.items[0].elements.funcs[0] = null;

    // メモリ不変条件の破れ（min と data.len の不一致）。
    sample.store.mems.items[0].type.limits.min = 2;
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.mems.items[0].type.limits.min = 1;

    // メモリ不変条件の破れ（min > max）。
    sample.store.mems.items[0].type.limits.max = 0;
    try testing.expectError(error.InvalidAddress, validateEngine(testing.allocator, &sample.store, &loaded));
}

test "validateEngine rejects function instances with mismatched types" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};

    // wasm 関数: 宣言型 ()->i32 と FuncInst.type が食い違う。
    const orig_wasm_type = sample.store.funcs.items[0].type;
    sample.store.funcs.items[0].type = .{ .params = &.{}, .results = &.{} };
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.funcs.items[0].type = orig_wasm_type;

    // host 関数: WASI args_get の署名と食い違う（結果 0 個）。
    const orig_host_type = sample.store.funcs.items[1].type;
    sample.store.funcs.items[1].type = .{ .params = &.{}, .results = &.{} };
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.funcs.items[1].type = orig_host_type;

    // 正常な状態には戻っている。
    try validateEngine(testing.allocator, &sample.store, &loaded);
}

test "validateEngine rejects mapped memory and table type mismatches" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};

    // 宣言は i32 memory なのに Store 側が i64 アドレス。
    sample.store.mems.items[0].type.limits.addr_type = .i64;
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.mems.items[0].type.limits.addr_type = .i32;

    // 宣言は i32 table なのに Store 側が i64 アドレス。
    sample.store.tables.items[0].type.limits.addr_type = .i64;
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.tables.items[0].type.limits.addr_type = .i32;

    // 定義テーブルの要素型が宣言と食い違う。
    sample.store.tables.items[0].type.elem_type = .externref;
    try testing.expectError(error.InvalidValType, validateEngine(testing.allocator, &sample.store, &loaded));
    sample.store.tables.items[0].type.elem_type = .funcref;

    try validateEngine(testing.allocator, &sample.store, &loaded);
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
    try validateEngine(testing.allocator, &sample.store, &loaded);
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
    try testing.expectError(error.InvalidTypeIndex, validateEngine(testing.allocator, &sample.store, &loaded));
    loaded[0].module.types = orig_types;

    // 再帰グループの範囲が types.len を超える。
    const bad_start = [_]module.RecGroup{.{ .start = 1, .count = 1 }};
    loaded[0].module.rec_groups = &bad_start;
    try testing.expectError(error.InvalidTypeIndex, validateEngine(testing.allocator, &sample.store, &loaded));

    const bad_count = [_]module.RecGroup{.{ .start = 0, .count = 2 }};
    loaded[0].module.rec_groups = &bad_count;
    try testing.expectError(error.InvalidTypeIndex, validateEngine(testing.allocator, &sample.store, &loaded));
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

test "roundtrip preserves GC heap values" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const fields = [_]Value{ .{ .i32 = 7 }, .{ .i31 = 0x12345 } };
    _ = try s.allocateStruct(0, 1, &fields);
    const elements = [_]Value{ .{ .struct_ref = 0 }, .{ .array_ref = null } };
    _ = try s.allocateArray(0, 2, &elements);
    _ = try s.allocateGlobal(.{ .value = .{ .i31 = 42 }, .mutable = true });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqual(@as(usize, 1), d.structs.items.len);
    try testing.expectEqual(@as(usize, 1), d.arrays.items.len);
    try testing.expectEqual(@as(u32, 0), d.structs.items[0].module_idx);
    try testing.expectEqual(@as(u32, 1), d.structs.items[0].type_idx);
    try testing.expectEqual(@as(usize, 2), d.structs.items[0].fields.len);
    try testing.expect(d.structs.items[0].fields[0].eql(fields[0]));
    try testing.expect(d.structs.items[0].fields[1].eql(fields[1]));
    try testing.expectEqual(@as(usize, 2), d.arrays.items[0].elements.len);
    try testing.expect(d.arrays.items[0].elements[0].eql(elements[0]));
    try testing.expect(d.arrays.items[0].elements[1].eql(elements[1]));
    try testing.expect(d.globals.items[0].value.eql(.{ .i31 = 42 }));
}

test "validateImportedGlobalAndTableTypes rejects cross-module type mismatches" {
    const alloc = testing.allocator;
    var loaded = [_]Loaded{
        .{ .arena = std.heap.ArenaAllocator.init(alloc), .module = undefined, .instance = undefined },
        .{ .arena = std.heap.ArenaAllocator.init(alloc), .module = undefined, .instance = undefined },
    };
    defer loaded[1].arena.deinit();
    defer loaded[0].arena.deinit();
    const a0 = loaded[0].arena.allocator();
    const a1 = loaded[1].arena.allocator();

    const types0 = try a0.alloc(module.SubType, 1);
    types0[0] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };

    const types1 = try a1.alloc(module.SubType, 2);
    types1[0] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i32 }, .mutable = false }} } } };
    types1[1] = .{ .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = .i64 }, .mutable = false }} } } };

    const ref0 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } };
    const ref1 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const table0 = module.TableType{ .elem_type = ref0, .limits = .{ .min = 1, .max = null } };
    const tables0 = try a0.alloc(module.TableType, 1);
    tables0[0] = table0;
    const globals0 = try a0.alloc(module.Global, 1);
    globals0[0] = .{ .type = .{ .val_type = ref0, .mutable = true }, .init = &.{} };
    const itables0 = try a0.alloc(u32, 1);
    itables0[0] = 0;
    const iglobals0 = try a0.alloc(u32, 1);
    iglobals0[0] = 0;
    loaded[0].module = .{
        .types = types0,
        .imports = &.{},
        .funcs = &.{},
        .tables = tables0,
        .mems = &.{},
        .globals = globals0,
        .exports = &.{},
        .start = null,
        .bodies = &.{},
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    loaded[0].instance = .{
        .funcs = &.{},
        .mems = &.{},
        .globals = iglobals0,
        .tables = itables0,
        .tags = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };

    const imports1 = try a1.alloc(module.Import, 2);
    imports1[0] = .{ .module = "m", .name = "t", .desc = .{ .table = table0 } };
    imports1[1] = .{ .module = "m", .name = "g", .desc = .{ .global = .{ .val_type = ref1, .mutable = true } } };
    const itables1 = try a1.alloc(u32, 1);
    itables1[0] = 0;
    const iglobals1 = try a1.alloc(u32, 1);
    iglobals1[0] = 0;
    loaded[1].module = .{
        .types = types1,
        .imports = imports1,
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
    loaded[1].instance = .{
        .funcs = &.{},
        .mems = &.{},
        .globals = iglobals1,
        .tables = itables1,
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };

    // グローバル型が型空間を跨いで不一致。
    try testing.expectError(error.InvalidValType, validateImportedGlobalAndTableTypes(alloc, &loaded));
    imports1[1].desc = .{ .global = .{ .val_type = ref0, .mutable = true } };
    try validateImportedGlobalAndTableTypes(alloc, &loaded);

    // 可変性の不一致。
    imports1[1].desc = .{ .global = .{ .val_type = ref0, .mutable = false } };
    try testing.expectError(error.InvalidValType, validateImportedGlobalAndTableTypes(alloc, &loaded));
    imports1[1].desc = .{ .global = .{ .val_type = ref0, .mutable = true } };

    // テーブル要素型が型空間を跨いで不一致。
    imports1[0].desc = .{ .table = .{ .elem_type = ref1, .limits = .{ .min = 1, .max = null } } };
    try testing.expectError(error.InvalidValType, validateImportedGlobalAndTableTypes(alloc, &loaded));
}

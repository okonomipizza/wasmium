const std = @import("std");
const store = @import("store.zig");
const module = @import("module.zig");
const value = @import("value.zig");

const Store = store.Store;
const ValType = value.ValType;
const Value = value.Value;

/// このエンジンバージョンを表す semver 文字列。snapshot ヘッダに埋め込む。
/// `build.zig.zon` の `.version` と手動で同期する（現段階では注入しない）。
pub const engine_version: []const u8 = "0.0.0";

/// snapshot の識別マジック（4 バイト）。
pub const magic: []const u8 = "wsmp";

/// フォーマット版。payload は固定レイアウトなので、互換性はこの version に
/// 全責任を持たせる。不一致は reject（migration は将来）。
pub const format_version: u32 = 1;

/// ヘッダの TLV セクション種別。
const SECTION_ENGINE_VERSION: u8 = 1;

/// Code union のタグ（`wasm` が先、`host` が後）。
const CODE_WASM: u8 = 0;
const CODE_HOST: u8 = 1;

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
    TrailingData,
};

/// `Store` を snapshot バイト列へ直列化する。返り値は呼び出し側が解放する。
pub fn serializeStore(alloc: std.mem.Allocator, s: *const Store) std.mem.Allocator.Error![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var w = Writer{ .alloc = alloc, .list = &out };

    try w.bytes(magic);
    try w.int(u32, format_version);

    // ヘッダ（TLV セクション列）を先に組み立て、その長さを書く。
    var header = std.ArrayList(u8).empty;
    defer header.deinit(alloc);
    var hw = Writer{ .alloc = alloc, .list = &header };
    try writeSection(&hw, SECTION_ENGINE_VERSION, engine_version);

    try w.int(u32, @intCast(header.items.len));
    try w.bytes(header.items);

    // payload（Store 本体）を先に組み立て、その全長を書く。
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(alloc);
    var pw = Writer{ .alloc = alloc, .list = &payload };
    try writeStoreBody(&pw, s);

    try w.int(u64, @intCast(payload.items.len));
    try w.bytes(payload.items);

    return out.toOwnedSlice(alloc);
}

/// snapshot バイト列から `Store` を復元する。返り値は `Store.deinit` で解放する。
pub fn deserializeStore(alloc: std.mem.Allocator, bytes: []const u8) DeserializeError!Store {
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

    var pr = Reader{ .bytes = payload };
    var s = Store.init(alloc);
    errdefer s.deinit();
    try readStoreBody(alloc, &pr, &s);
    if (pr.remaining() != 0) return error.TrailingData;

    return s;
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

fn writeStoreBody(w: *Writer, s: *const Store) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(s.funcs.items.len));
    for (s.funcs.items) |f| try writeFunc(w, f);

    try w.int(u32, @intCast(s.mems.items.len));
    for (s.mems.items) |m| try writeMem(w, m);

    try w.int(u32, @intCast(s.globals.items.len));
    for (s.globals.items) |g| try writeGlobal(w, g);

    try w.int(u32, @intCast(s.tables.items.len));
    for (s.tables.items) |t| try writeTable(w, t);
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
    for (ft.params) |p| try w.byte(@intFromEnum(p));
    try w.int(u32, @intCast(ft.results.len));
    for (ft.results) |r| try w.byte(@intFromEnum(r));
}

fn writeLimits(w: *Writer, l: module.Limits) std.mem.Allocator.Error!void {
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

fn writeGlobal(w: *Writer, g: store.GlobalInst) std.mem.Allocator.Error!void {
    try writeValue(w, g.value);
    try w.byte(@intFromBool(g.mutable));
}

fn writeValue(w: *Writer, v: Value) std.mem.Allocator.Error!void {
    // タグは ValType の enum 順（i32=0, i64=1, f32=2, f64=3）。
    // 浮動小数は @bitCast で生ビットを保存（NaN ペイロード・±0 を壊さない）。
    try w.byte(@intFromEnum(std.meta.activeTag(v)));
    switch (v) {
        .i32 => |x| try w.int(i32, x),
        .i64 => |x| try w.int(i64, x),
        .f32 => |x| try w.int(u32, @bitCast(x)),
        .f64 => |x| try w.int(u64, @bitCast(x)),
    }
}

fn writeTable(w: *Writer, t: store.TableInst) std.mem.Allocator.Error!void {
    try writeLimits(w, t.type.limits);
    try w.int(u32, @intCast(t.elements.len));
    for (t.elements) |e| {
        if (e) |addr| {
            try w.byte(1);
            try w.int(u32, addr);
        } else {
            try w.byte(0);
        }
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

    fn boolean(self: *Reader) DeserializeError!bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        };
    }
};

fn decodeValType(b: u8) DeserializeError!ValType {
    // ValType は enum(u8) で i32=0, i64=1, f32=2, f64=3。
    return switch (b) {
        @intFromEnum(ValType.i32) => .i32,
        @intFromEnum(ValType.i64) => .i64,
        @intFromEnum(ValType.f32) => .f32,
        @intFromEnum(ValType.f64) => .f64,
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
        const f = try readFunc(r);
        // 入力バッファを借用した type を Store 所有の arena へ複製する。
        const owned = try s.dupeFuncType(f.type);
        try s.funcs.append(alloc, .{ .type = owned, .code = f.code });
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
}

fn readFunc(r: *Reader) DeserializeError!store.FuncInst {
    const ft = try readFuncType(r);
    const tag = try r.byte();
    const code = switch (tag) {
        CODE_WASM => store.Code{ .wasm = .{ .module = try r.int(u32), .func = try r.int(u32) } },
        CODE_HOST => store.Code{ .host = try r.int(u32) },
        else => return error.InvalidCodeTag,
    };
    return .{ .type = ft, .code = code };
}

fn readFuncType(r: *Reader) DeserializeError!module.FuncType {
    const params_len = try r.int(u32);
    const params_bytes = try r.take(@intCast(params_len));
    for (params_bytes) |b| _ = try decodeValType(b);
    const results_len = try r.int(u32);
    const results_bytes = try r.take(@intCast(results_len));
    for (results_bytes) |b| _ = try decodeValType(b);
    return .{
        .params = std.mem.bytesAsSlice(ValType, params_bytes),
        .results = std.mem.bytesAsSlice(ValType, results_bytes),
    };
}

fn readLimits(r: *Reader) DeserializeError!module.Limits {
    const min = try r.int(u64);
    const max = if (try r.boolean()) try r.int(u64) else null;
    return .{ .min = min, .max = max };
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
        @intFromEnum(ValType.i32) => Value{ .i32 = try r.int(i32) },
        @intFromEnum(ValType.i64) => Value{ .i64 = try r.int(i64) },
        @intFromEnum(ValType.f32) => Value{ .f32 = @bitCast(try r.int(u32)) },
        @intFromEnum(ValType.f64) => Value{ .f64 = @bitCast(try r.int(u64)) },
        else => error.InvalidValType,
    };
}

fn readTable(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const limits = try readLimits(r);
    const len = try r.int(u32);
    const elements = try alloc.alloc(?store.FuncAddr, @intCast(len));
    errdefer alloc.free(elements);
    for (elements) |*e| {
        e.* = if (try r.boolean()) try r.int(u32) else null;
    }
    try s.tables.append(alloc, .{ .type = .{ .limits = limits }, .elements = elements });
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

    const t = try s.allocateTable(.{ .limits = .{ .min = 2, .max = null } });
    s.table(t).elements[1] = 0;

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
    try testing.expectEqualSlices(?store.FuncAddr, s.tables.items[0].elements, d.tables.items[0].elements);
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
    // 空の store body（4 リストとも長さ 0）+ 余分な 1 バイト。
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
    // min = 0（8 バイト）+ 不正な max 存在フラグ（2）。
    var r = Reader{ .bytes = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 2 } };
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

    // 空の Store（4 リストとも長さ 0）。
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(testing.allocator);
    var pw = Writer{ .alloc = testing.allocator, .list = &payload };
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
    try testing.expectEqual(ValType.i32, try decodeValType(0));
    try testing.expectEqual(ValType.i64, try decodeValType(1));
    try testing.expectEqual(ValType.f32, try decodeValType(2));
    try testing.expectEqual(ValType.f64, try decodeValType(3));
    try testing.expectError(error.InvalidValType, decodeValType(4));
    try testing.expectError(error.InvalidValType, decodeValType(255));
}

test "readValue rejects invalid tag" {
    var r = Reader{ .bytes = &.{4} };
    try testing.expectError(error.InvalidValType, readValue(&r));
}

test "readFunc rejects invalid code tag" {
    // 空の func type（params_len=0, results_len=0）+ 不正な code タグ。
    var r = Reader{ .bytes = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 2 } };
    try testing.expectError(error.InvalidCodeTag, readFunc(&r));
}

fn emptySnapshot() ![]u8 {
    var es = Store.init(testing.allocator);
    defer es.deinit();
    return serializeStore(testing.allocator, &es);
}

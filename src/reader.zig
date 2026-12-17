const std = @import("std");

pub const Error = error{
    UnexpectedEnd,
    Leb128Overflow,
};

/// バイト列に対するカーソル付きリーダー。
///
/// WebAssembly バイナリ形式のデコードに使う低レベルプリミティブ。
/// すべての読み取りは境界チェックを行い、LEB128 は spec の
/// 「最大バイト数」「未使用ビット」制約も検証する。
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    pub fn remaining(self: *const Reader) usize {
        return self.data.len - self.pos;
    }

    pub fn eof(self: *const Reader) bool {
        return self.pos >= self.data.len;
    }

    pub fn readByte(self: *Reader) Error!u8 {
        if (self.pos >= self.data.len) return Error.UnexpectedEnd;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    /// 次に読まれるバイトを消費せずに返す。
    pub fn peekByte(self: *const Reader) Error!u8 {
        if (self.pos >= self.data.len) return Error.UnexpectedEnd;
        return self.data[self.pos];
    }

    pub fn readBytes(self: *Reader, n: usize) Error![]const u8 {
        if (self.remaining() < n) return Error.UnexpectedEnd;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    /// 長さ前置きのバイト列（name や byte 列のエンコーディング）。
    pub fn readByteVec(self: *Reader) Error![]const u8 {
        const len = try self.readUleb32();
        return self.readBytes(len);
    }

    pub fn readUleb32(self: *Reader) Error!u32 {
        return readUleb(self, u32);
    }

    pub fn readUleb64(self: *Reader) Error!u64 {
        return readUleb(self, u64);
    }

    pub fn readSleb32(self: *Reader) Error!i32 {
        return readSleb(self, i32);
    }

    pub fn readSleb64(self: *Reader) Error!i64 {
        return readSleb(self, i64);
    }

    /// signed 33-bit LEB128（block type の type index 用、s33）。
    /// 値は 33 ビット符号付きとして符号拡張して i64 で返す。
    pub fn readSleb33(self: *Reader) Error!i64 {
        return readSleb33Impl(self);
    }
};

/// unsigned LEB128。最大 ceil(bits/7) バイト。最終バイトの未使用ビットは 0 必須。
fn readUleb(self: *Reader, comptime T: type) Error!T {
    comptime {
        if (T != u32 and T != u64) @compileError("readUleb supports u32/u64 only");
    }
    const bits: usize = @bitSizeOf(T);
    const max_bytes: usize = (bits + 6) / 7;
    var result: T = 0;
    var i: usize = 0;
    while (i < max_bytes) : (i += 1) {
        const byte = try self.readByte();
        const shift: usize = i * 7;
        if (i == max_bytes - 1) {
            // 最終バイトは 7 ビット未満しか使えない。
            const usable: usize = bits - shift;
            const mask: u8 = @intCast((@as(u16, 1) << @intCast(usable)) - 1);
            // 未使用ビットまたは継続ビットが立っていれば不正。
            if (byte & ~mask != 0) return Error.Leb128Overflow;
            result |= @as(T, byte & mask) << @intCast(shift);
            return result;
        }
        result |= @as(T, byte & 0x7F) << @intCast(shift);
        if (byte & 0x80 == 0) return result;
    }
    return Error.Leb128Overflow;
}

/// signed LEB128。最大 ceil(bits/7) バイト。符号拡張と未使用ビットの符号一致を検証。
fn readSleb(self: *Reader, comptime T: type) Error!T {
    comptime {
        if (T != i32 and T != i64) @compileError("readSleb supports i32/i64 only");
    }
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const bits: usize = @bitSizeOf(T);
    const max_bytes: usize = (bits + 6) / 7;
    var result: U = 0;
    var shift: usize = 0;
    var byte: u8 = 0;
    var i: usize = 0;
    while (true) {
        if (i >= max_bytes) return Error.Leb128Overflow;
        byte = try self.readByte();
        result |= @as(U, byte & 0x7F) << @intCast(shift);
        shift += 7;
        i += 1;
        if (byte & 0x80 == 0) break;
    }

    // 符号拡張: 上位に空きがあり、最終バイトの符号ビット(0x40)が立っていれば 1 で埋める。
    if (shift < bits and (byte & 0x40) != 0) {
        result |= (~@as(U, 0)) << @intCast(shift);
    }

    // 最終バイトの未使用ビットは符号ビットと一致しなければならない。
    const shift_start: usize = shift - 7; // 最終バイトのペイロード開始ビット位置
    if (shift_start + 7 > bits) {
        const sign_pos: usize = bits - 1 - shift_start; // 値内の符号ビットが最終バイトのどの位置に来るか
        const sign: u1 = @intCast((byte >> @intCast(sign_pos)) & 1);
        const unused_start: usize = sign_pos + 1;
        const low_mask: u8 = @intCast((@as(u16, 1) << @intCast(unused_start)) - 1);
        const unused_mask: u8 = @as(u8, 0x7F) & ~low_mask;
        const expect: u8 = if (sign == 1) unused_mask else 0;
        if (byte & unused_mask != expect) return Error.Leb128Overflow;
    }

    return @bitCast(result);
}

/// signed 33-bit LEB128。i32/i64 と符号拡張境界（33 ビット）が異なるため専用実装。
fn readSleb33Impl(self: *Reader) Error!i64 {
    const bits: usize = 33;
    const max_bytes: usize = (bits + 6) / 7; // 5
    var result: u64 = 0;
    var shift: usize = 0;
    var byte: u8 = 0;
    var i: usize = 0;
    while (true) {
        if (i >= max_bytes) return Error.Leb128Overflow;
        byte = try self.readByte();
        result |= @as(u64, byte & 0x7F) << @intCast(shift);
        shift += 7;
        i += 1;
        if (byte & 0x80 == 0) break;
    }

    if (shift >= bits) {
        // 満杯（5 バイト）: 33 ビットを超える未使用ビットは符号ビット（bit 32）と一致。
        const shift_start: usize = shift - 7;
        const sign_pos: usize = bits - 1 - shift_start;
        const sign: u1 = @intCast((byte >> @intCast(sign_pos)) & 1);
        const unused_start: usize = sign_pos + 1;
        const low_mask: u8 = @intCast((@as(u16, 1) << @intCast(unused_start)) - 1);
        const unused_mask: u8 = @as(u8, 0x7F) & ~low_mask;
        const expect: u8 = if (sign == 1) unused_mask else 0;
        if (byte & unused_mask != expect) return Error.Leb128Overflow;
        // 33 ビットへマスクし、符号ビット（bit 32）で 64 ビットへ符号拡張。
        result &= (@as(u64, 1) << 33) - 1;
        if (sign == 1) result |= ~@as(u64, 0) << 33;
    } else {
        // 短い値: 最終バイトの符号ビット(0x40)が立っていれば符号拡張。
        if (byte & 0x40 != 0) result |= ~@as(u64, 0) << @intCast(shift);
    }

    return @bitCast(result);
}

const testing = std.testing;

fn expectUleb32(bytes: []const u8, want: u32) !void {
    var r = Reader.init(bytes);
    try testing.expectEqual(want, try r.readUleb32());
    try testing.expect(r.eof());
}

fn expectUleb64(bytes: []const u8, want: u64) !void {
    var r = Reader.init(bytes);
    try testing.expectEqual(want, try r.readUleb64());
    try testing.expect(r.eof());
}

fn expectSleb32(bytes: []const u8, want: i32) !void {
    var r = Reader.init(bytes);
    try testing.expectEqual(want, try r.readSleb32());
    try testing.expect(r.eof());
}

fn expectSleb64(bytes: []const u8, want: i64) !void {
    var r = Reader.init(bytes);
    try testing.expectEqual(want, try r.readSleb64());
    try testing.expect(r.eof());
}

fn expectSleb33(bytes: []const u8, want: i64) !void {
    var r = Reader.init(bytes);
    try testing.expectEqual(want, try r.readSleb33());
    try testing.expect(r.eof());
}

test "uleb32 valid encodings" {
    try expectUleb32(&.{0x00}, 0);
    try expectUleb32(&.{0x7F}, 127);
    try expectUleb32(&.{ 0x80, 0x01 }, 128);
    try expectUleb32(&.{ 0xAC, 0x02 }, 300);
    try expectUleb32(&.{ 0xE5, 0x8E, 0x26 }, 624485);
    try expectUleb32(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F }, std.math.maxInt(u32));
}

test "uleb32 trailing zero allowed" {
    // spec では 0x83 0x00 も 3 の有効なエンコーディング。
    try expectUleb32(&.{ 0x83, 0x00 }, 3);
}

test "uleb32 rejects malformed" {
    // 最終（5 番目）バイトの未使用ビットが 0 でない（0x1F のビット 4 が余剰）。
    var r = Reader.init(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x1F });
    try testing.expectError(Error.Leb128Overflow, r.readUleb32());
    // バイト数超過（6 バイト）。
    var r2 = Reader.init(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(Error.Leb128Overflow, r2.readUleb32());
}

test "uleb64 valid encodings" {
    try expectUleb64(&.{0x00}, 0);
    try expectUleb64(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01 }, std.math.maxInt(u64));
}

test "sleb32 valid encodings" {
    try expectSleb32(&.{0x00}, 0);
    try expectSleb32(&.{0x7F}, -1);
    try expectSleb32(&.{0x7E}, -2);
    try expectSleb32(&.{0x40}, -64);
    try expectSleb32(&.{ 0xBF, 0x7F }, -65);
    try expectSleb32(&.{ 0xC0, 0x00 }, 64);
    try expectSleb32(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x07 }, std.math.maxInt(i32));
    try expectSleb32(&.{ 0x80, 0x80, 0x80, 0x80, 0x78 }, std.math.minInt(i32));
}

test "sleb64 valid encodings" {
    try expectSleb64(&.{0x00}, 0);
    try expectSleb64(&.{0x7F}, -1);
    // max i64: 0x7FFFFFFFFFFFFFFF
    try expectSleb64(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00 }, std.math.maxInt(i64));
    // min i64: 0x8000000000000000
    try expectSleb64(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F }, std.math.minInt(i64));
}

test "sleb33 valid encodings" {
    try expectSleb33(&.{0x00}, 0);
    try expectSleb33(&.{0x01}, 1);
    try expectSleb33(&.{0x7F}, -1);
    try expectSleb33(&.{0x7E}, -2);
    // 非カノニカルな 5 バイトの -1（符号拡張ビットが 33/34 ビット目まで 1）。
    try expectSleb33(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x7F }, -1);
    // max 非負 s33（bit 32 = 0）: 2^32 - 1 = 0xFFFFFFFF。
    try expectSleb33(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F }, 4294967295);
    // 2^31 - 1 = 0x7FFFFFFF（符号ビット直下まで 1 の正値）。
    try expectSleb33(&.{ 0xFF, 0xFF, 0xFF, 0xFF, 0x07 }, std.math.maxInt(i32));
    // min s33: -2^32 = 0x100000000 の符号拡張（5 バイト）。
    try expectSleb33(&.{ 0x80, 0x80, 0x80, 0x80, 0x70 }, -4294967296);
}

test "sleb33 rejects malformed" {
    // 6 バイトは s33 の最大 5 バイトを超える。
    var r = Reader.init(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(Error.Leb128Overflow, r.readSleb33());
    // 満杯（5 バイト）で未使用ビットが符号ビットと不一致（sign == 0 なのに未使用ビットが 1）。
    // 0x80 0x80 0x80 0x80 0x20: 最終バイト 0x20 は bit 5 が 1（未使用）で符号ビット（bit 4）は 0。
    var r2 = Reader.init(&.{ 0x80, 0x80, 0x80, 0x80, 0x20 });
    try testing.expectError(Error.Leb128Overflow, r2.readSleb33());
    // 満杯（5 バイト）で sign == 1 なのに未使用ビットが 0（符号拡張不一致）。
    // 0x80 0x80 0x80 0x80 0x10: 最終バイト 0x10 は符号ビット（bit 4）が 1 で未使用ビット（bit 5,6）が 0。
    var r3 = Reader.init(&.{ 0x80, 0x80, 0x80, 0x80, 0x10 });
    try testing.expectError(Error.Leb128Overflow, r3.readSleb33());
}

test "sleb32 rejects malformed" {
    // 最終バイトの未使用ビットが符号と不一致（0x83 0x3E は s8 として不正だが、
    // s32 では符号拡張後の未使用ビットが不整合にならないケースもあり、
    // ここでは 6 バイト超過を確認する）。
    var r = Reader.init(&.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 });
    try testing.expectError(Error.Leb128Overflow, r.readSleb32());
}

test "readByteVec reads length-prefixed bytes" {
    var r = Reader.init(&.{ 0x03, 'a', 'b', 'c' });
    const s = try r.readByteVec();
    try testing.expectEqualStrings("abc", s);
    try testing.expect(r.eof());
}

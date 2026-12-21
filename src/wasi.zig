//! WASI preview1 (`wasi_snapshot_preview1`) の型・実行時状態・host 関数。
//!
//! 現時点では「hello world を動かす最小セット」を実装する。ファイル
//! システム（path_*）、ソケット、poll 等は後続マイルストーンで追加する。
//!
//! host 関数は `userdata` 経由で `WasiCtx` を共有する。呼び出し側の線形
//! メモリは `HostCtx.memory` として渡される。境界外ポインタは仕様どおり
//! trap（`error.OutOfBoundsMemoryAccess`）する。

const std = @import("std");
const interp = @import("interp.zig");
const store = @import("store.zig");
const value = @import("value.zig");
const module = @import("module.zig");

const HostCtx = interp.HostCtx;
const HostFunc = interp.HostFunc;
const Error = interp.Error;
const Value = value.Value;
const FuncType = module.FuncType;
const ValType = value.ValType;
const Store = store.Store;

/// WASI のエラーコード。witx の `(enum (@witx tag u16) ...)` は
/// POSIX とは独立した「宣言順の連番」である点に注意（success = 0）。
pub const Errno = enum(u16) {
    success = 0,
    @"2big" = 1,
    acces = 2,
    addrinuse = 3,
    addrnotavail = 4,
    afnosupport = 5,
    again = 6,
    already = 7,
    badf = 8,
    badmsg = 9,
    busy = 10,
    canceled = 11,
    child = 12,
    connaborted = 13,
    connrefused = 14,
    connreset = 15,
    deadlk = 16,
    destaddrreq = 17,
    dom = 18,
    dquot = 19,
    exist = 20,
    fault = 21,
    fbig = 22,
    hostunreach = 23,
    idrm = 24,
    ilseq = 25,
    inprogress = 26,
    intr = 27,
    inval = 28,
    io = 29,
    isconn = 30,
    isdir = 31,
    loop = 32,
    mfile = 33,
    mlink = 34,
    msgsize = 35,
    multihop = 36,
    nametoolong = 37,
    netdown = 38,
    netreset = 39,
    netunreach = 40,
    nfile = 41,
    nobufs = 42,
    nodev = 43,
    noent = 44,
    noexec = 45,
    nolck = 46,
    nolink = 47,
    nomem = 48,
    nomsg = 49,
    noprotoopt = 50,
    nospc = 51,
    nosys = 52,
    notconn = 53,
    notdir = 54,
    notempty = 55,
    notrecoverable = 56,
    notsock = 57,
    notsup = 58,
    notty = 59,
    nxio = 60,
    overflow = 61,
    ownerdead = 62,
    perm = 63,
    pipe = 64,
    proto = 65,
    protonosupport = 66,
    prototype = 67,
    range = 68,
    rofs = 69,
    spipe = 70,
    srch = 71,
    stale = 72,
    timedout = 73,
    txtbsy = 74,
    xdev = 75,
    notcapable = 76,
};

/// WASI の実行時状態。host 関数は `HostCtx.userdata` 経由でこれを共有する。
///
/// 出力（stdout / stderr）はグローバルな標準出力へ直結せず、バッファに
/// 溜める。CLI や埋め込み側が `deinit` 前に読み出す。将来的にストリーム
/// 出力（writer コールバック）へ差し替えられるよう、ここに集約しておく。
pub const WasiCtx = struct {
    alloc: std.mem.Allocator,
    /// コマンドライン引数（argv[0] はプログラム名）。
    /// 借用スライスであり、呼び出し側が所有する。ctx の生存期間中は
    /// 内容を有効に保つこと（stdout / stderr と異なりコピーしない）。
    args: []const []const u8,
    /// 環境変数（`KEY=VAL` 形式）。args と同様、呼び出し側所有。
    environ: []const []const u8,
    /// fd 1（stdout）への書き込み先。
    stdout: std.ArrayList(u8),
    /// fd 2（stderr）への書き込み先。
    stderr: std.ArrayList(u8),
    /// proc_exit がセットする終了コード。
    exit_code: ?u32 = null,
    /// random_get 用の PRNG 状態（呼び出しごとに前進し、同一シーケンスの
    /// 繰り返しを防ぐ）。TODO: OS のエントロピー源でシードする。
    prng: std.Random.DefaultPrng,

    pub fn init(alloc: std.mem.Allocator, args: []const []const u8, environ: []const []const u8) WasiCtx {
        return .{
            .alloc = alloc,
            .args = args,
            .environ = environ,
            .stdout = .empty,
            .stderr = .empty,
            .prng = std.Random.DefaultPrng.init(0x9E37_79B9_7F4A_7C15),
        };
    }

    pub fn deinit(self: *WasiCtx) void {
        self.stdout.deinit(self.alloc);
        self.stderr.deinit(self.alloc);
    }
};

/// enum のフィールド数（Zig 0.16/0.17 両対応）。
fn enumFieldCount(comptime T: type) usize {
    const info = @typeInfo(T).@"enum";
    const TI = @TypeOf(info);
    if (comptime @hasField(TI, "field_names")) return info.field_names.len;
    return info.fields.len;
}

/// host 関数のインデックス（`hostFuncs` が返す配列の添字）。
/// import 名（`wasi_snapshot_preview1.<name>`）と 1:1 対応し、
/// `std.meta.stringToEnum(Fn, name)` で解決できる。
pub const Fn = enum {
    args_get,
    args_sizes_get,
    environ_get,
    environ_sizes_get,
    clock_res_get,
    clock_time_get,
    fd_close,
    fd_fdstat_get,
    fd_read,
    fd_seek,
    fd_tell,
    fd_write,
    fd_prestat_get,
    fd_prestat_dir_name,
    proc_exit,
    random_get,
    sched_yield,
};

// ---- メモリ/ヘルパ ----

fn wasiCtx(ctx: HostCtx) *WasiCtx {
    return @ptrCast(@alignCast(ctx.userdata.?));
}

fn mem(ctx: HostCtx) Error![]u8 {
    return ctx.memory orelse error.NoMemory;
}

/// 生の u32 ポインタ値を検証済みオフセットへ変換する（負値は巨大 u32 と
/// なり境界外になるため自然に trap する）。
fn u32Off(raw: u32, m: []u8, n: usize) Error!usize {
    const off: usize = raw;
    if (off + n > m.len) return error.OutOfBoundsMemoryAccess;
    return off;
}

fn ptrOff(v: Value, m: []u8, n: usize) Error!usize {
    return u32Off(@bitCast(v.i32), m, n);
}

fn readLE(comptime T: type, b: []const u8) T {
    var r: T = 0;
    inline for (0..@sizeOf(T)) |i| r |= @as(T, b[i]) << @intCast(i * 8);
    return r;
}

fn writeLE(comptime T: type, b: []u8, v: T) void {
    inline for (0..@sizeOf(T)) |i| b[i] = @truncate(v >> @intCast(i * 8));
}

fn readU32(m: []u8, off: usize) Error!u32 {
    if (off + 4 > m.len) return error.OutOfBoundsMemoryAccess;
    return readLE(u32, m[off..][0..4]);
}

fn writeU32(m: []u8, off: usize, v: u32) Error!void {
    if (off + 4 > m.len) return error.OutOfBoundsMemoryAccess;
    writeLE(u32, m[off..][0..4], v);
}

fn writeU64(m: []u8, off: usize, v: u64) Error!void {
    if (off + 8 > m.len) return error.OutOfBoundsMemoryAccess;
    writeLE(u64, m[off..][0..8], v);
}

fn readU64(m: []u8, off: usize) Error!u64 {
    if (off + 8 > m.len) return error.OutOfBoundsMemoryAccess;
    return readLE(u64, m[off..][0..8]);
}

fn ok(results: []Value) void {
    results[0] = .{ .i32 = 0 };
}

fn errno(results: []Value, e: Errno) void {
    results[0] = .{ .i32 = @intFromEnum(e) };
}

fn ft(params: []const ValType, results: []const ValType) FuncType {
    return .{ .params = params, .results = results };
}

// ---- host 関数 ----

fn argsGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const argv_off = try ptrOff(args[0], m, w.args.len * 4);
    var buf_size: usize = 0;
    for (w.args) |a| buf_size += a.len + 1;
    const buf_off = try ptrOff(args[1], m, buf_size);
    var cursor = buf_off;
    for (w.args, 0..) |a, i| {
        try writeU32(m, argv_off + i * 4, @intCast(cursor));
        @memcpy(m[cursor..][0..a.len], a);
        m[cursor + a.len] = 0;
        cursor += a.len + 1;
    }
    ok(results);
}

fn argsSizesGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const off = try ptrOff(args[0], m, 8);
    var argc: u32 = 0;
    var buf_size: u32 = 0;
    for (w.args) |a| {
        argc += 1;
        buf_size += @intCast(a.len + 1);
    }
    try writeU32(m, off, argc);
    try writeU32(m, off + 4, buf_size);
    ok(results);
}

fn environGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const env_off = try ptrOff(args[0], m, w.environ.len * 4);
    var buf_size: usize = 0;
    for (w.environ) |e| buf_size += e.len + 1;
    const buf_off = try ptrOff(args[1], m, buf_size);
    var cursor = buf_off;
    for (w.environ, 0..) |e, i| {
        try writeU32(m, env_off + i * 4, @intCast(cursor));
        @memcpy(m[cursor..][0..e.len], e);
        m[cursor + e.len] = 0;
        cursor += e.len + 1;
    }
    ok(results);
}

fn environSizesGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const off = try ptrOff(args[0], m, 8);
    var count: u32 = 0;
    var buf_size: u32 = 0;
    for (w.environ) |e| {
        count += 1;
        buf_size += @intCast(e.len + 1);
    }
    try writeU32(m, off, count);
    try writeU32(m, off + 4, buf_size);
    ok(results);
}

fn clockResGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const id: u32 = @bitCast(args[0].i32);
    const off = try ptrOff(args[1], m, 8);
    switch (id) {
        // TODO: 実クロックの分解能を返す（現状は固定 1ns）。
        0, 1, 2, 3 => try writeU64(m, off, 1),
        else => return errno(results, .inval),
    }
    ok(results);
}

fn clockTimeGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const id: u32 = @bitCast(args[0].i32);
    const off = try ptrOff(args[2], m, 8);
    switch (id) {
        // TODO: 実際の時刻（realtime = エポックからのナノ秒等）を返す。
        // 現状は 0 を返す（hello world では clock を使わないため十分）。
        0, 1, 2, 3 => try writeU64(m, off, 0),
        else => return errno(results, .inval),
    }
    ok(results);
}

fn fdClose(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    const fd: u32 = @bitCast(args[0].i32);
    if (fd > 2) return errno(results, .badf);
    ok(results);
}

fn fdFdstatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const fd: u32 = @bitCast(args[0].i32);
    const off = try ptrOff(args[1], m, 24);
    if (fd > 2) return errno(results, .badf);
    // fdstat: fs_filetype(u8) / pad / fs_flags(u16) / pad / rights_base(u64) / rights_inheriting(u64)
    @memset(m[off..][0..24], 0);
    m[off] = 2; // filetype = character_device
    try writeU64(m, off + 8, std.math.maxInt(u64));
    try writeU64(m, off + 16, std.math.maxInt(u64));
    ok(results);
}

fn fdRead(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const fd: u32 = @bitCast(args[0].i32);
    if (fd != 0) return errno(results, .badf);
    // stdin は未実装（EOF）。
    const nread_off = try ptrOff(args[3], m, 4);
    try writeU32(m, nread_off, 0);
    ok(results);
}

fn fdSeek(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    const fd: u32 = @bitCast(args[0].i32);
    if (fd > 2) return errno(results, .badf);
    // stdio は文字デバイスなのでシーク不可。
    return errno(results, .spipe);
}

fn fdTell(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    const fd: u32 = @bitCast(args[0].i32);
    if (fd > 2) return errno(results, .badf);
    return errno(results, .spipe);
}

fn fdWrite(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const fd: u32 = @bitCast(args[0].i32);
    const iovs_len: usize = @as(u32, @bitCast(args[2].i32));
    const iovs_off = try ptrOff(args[1], m, iovs_len * 8);
    const nwritten_off = try ptrOff(args[3], m, 4);

    const out = switch (fd) {
        1 => &w.stdout,
        2 => &w.stderr,
        else => return errno(results, .badf),
    };

    var written: usize = 0;
    for (0..iovs_len) |i| {
        const base = iovs_off + i * 8;
        const buf: u32 = try readU32(m, base);
        const buf_len: usize = try readU32(m, base + 4);
        const buf_off = try u32Off(buf, m, buf_len);
        try out.appendSlice(w.alloc, m[buf_off..][0..buf_len]);
        written += buf_len;
    }
    try writeU32(m, nwritten_off, @intCast(written));
    ok(results);
}

fn fdPrestatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    // preopen は無いので常に badf（wasi-libc は fd 3 の問い合わせで停止する）。
    errno(results, .badf);
}

fn fdPrestatDirName(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    errno(results, .badf);
}

fn procExit(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = results;
    const w = wasiCtx(ctx);
    w.exit_code = @bitCast(args[0].i32);
    return error.ProcExit;
}

fn randomGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const len: usize = @as(u32, @bitCast(args[1].i32));
    const off = try ptrOff(args[0], m, len);
    w.prng.random().bytes(m[off..][0..len]);
    ok(results);
}

fn schedYield(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    ok(results);
}

/// host 関数の型（引数・戻り値の宣言）。
/// snapshot 検証と Engine のインポート型検査でも同じ定義を使う。
pub fn signature(f: Fn) FuncType {
    return switch (f) {
        .args_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .args_sizes_get => ft(&.{.i32}, &.{.i32}),
        .environ_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .environ_sizes_get => ft(&.{.i32}, &.{.i32}),
        .clock_res_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .clock_time_get => ft(&.{ .i32, .i64, .i32 }, &.{.i32}),
        .fd_close => ft(&.{.i32}, &.{.i32}),
        .fd_fdstat_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .fd_read => ft(&.{ .i32, .i32, .i32, .i32 }, &.{.i32}),
        .fd_seek => ft(&.{ .i32, .i64, .i32, .i32 }, &.{.i32}),
        .fd_tell => ft(&.{ .i32, .i32 }, &.{.i32}),
        .fd_write => ft(&.{ .i32, .i32, .i32, .i32 }, &.{.i32}),
        .fd_prestat_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .fd_prestat_dir_name => ft(&.{ .i32, .i32, .i32 }, &.{.i32}),
        .proc_exit => ft(&.{.i32}, &.{}),
        .random_get => ft(&.{ .i32, .i32 }, &.{.i32}),
        .sched_yield => ft(&.{}, &.{.i32}),
    };
}

/// モジュールが宣言したインポート関数型が host 実装に対して安全か。
/// 結果型は完全一致、引数型は host 署名の接頭辞と一致し、余分な引数は
/// 無視してよい（LLVM レガシー ABI の fd_fdstat_get 等を許容する）。
pub fn hostDeclaredTypeCompatible(f: Fn, declared: FuncType) bool {
    const sig = signature(f);
    if (declared.results.len != sig.results.len) return false;
    if (declared.params.len < sig.params.len) return false;
    for (sig.params, 0..) |sp, i| {
        if (!declared.params[i].eql(sp)) return false;
    }
    for (sig.results, 0..) |sr, i| {
        if (!declared.results[i].eql(sr)) return false;
    }
    return true;
}

/// WASI host 関数のレジストリを `Fn` の宣言順で返す。
/// 各要素の `userdata` は `ctx` に束縛される。
pub fn hostFuncs(ctx: *WasiCtx) [enumFieldCount(Fn)]HostFunc {
    return .{
        .{ .type = signature(.args_get), .userdata = ctx, .func = argsGet },
        .{ .type = signature(.args_sizes_get), .userdata = ctx, .func = argsSizesGet },
        .{ .type = signature(.environ_get), .userdata = ctx, .func = environGet },
        .{ .type = signature(.environ_sizes_get), .userdata = ctx, .func = environSizesGet },
        .{ .type = signature(.clock_res_get), .userdata = ctx, .func = clockResGet },
        .{ .type = signature(.clock_time_get), .userdata = ctx, .func = clockTimeGet },
        .{ .type = signature(.fd_close), .userdata = ctx, .func = fdClose },
        .{ .type = signature(.fd_fdstat_get), .userdata = ctx, .func = fdFdstatGet },
        .{ .type = signature(.fd_read), .userdata = ctx, .func = fdRead },
        .{ .type = signature(.fd_seek), .userdata = ctx, .func = fdSeek },
        .{ .type = signature(.fd_tell), .userdata = ctx, .func = fdTell },
        .{ .type = signature(.fd_write), .userdata = ctx, .func = fdWrite },
        .{ .type = signature(.fd_prestat_get), .userdata = ctx, .func = fdPrestatGet },
        .{ .type = signature(.fd_prestat_dir_name), .userdata = ctx, .func = fdPrestatDirName },
        .{ .type = signature(.proc_exit), .userdata = ctx, .func = procExit },
        .{ .type = signature(.random_get), .userdata = ctx, .func = randomGet },
        .{ .type = signature(.sched_yield), .userdata = ctx, .func = schedYield },
    };
}

// ---- テスト ----

const testing = std.testing;

const TestFixture = struct {
    st: Store,
    w: WasiCtx,
    mem: [256]u8,

    fn init() TestFixture {
        return .{
            .st = Store.init(testing.allocator),
            .w = WasiCtx.init(testing.allocator, &.{ "prog", "arg1" }, &.{"A=1"}),
            .mem = @as([256]u8, @splat(0)),
        };
    }

    fn deinit(self: *TestFixture) void {
        self.w.deinit();
        self.st.deinit();
    }

    fn ctx(self: *TestFixture) HostCtx {
        return .{ .store = &self.st, .memory = &self.mem, .userdata = &self.w };
    }
};

test "errno values are sequential" {
    // 全 77 値を検証。この列挙値は ABI に見えるので、並びや番号の
    // 入れ替わり・欠落を完全一致で確認する。
    const info = @typeInfo(Errno).@"enum";
    const TypeInfo = @TypeOf(info);
    const names: []const [:0]const u8 = if (comptime @hasField(TypeInfo, "field_names"))
        info.field_names
    else blk: {
        comptime var n: [info.fields.len][:0]const u8 = undefined;
        inline for (info.fields, 0..) |f, i| n[i] = f.name;
        break :blk &n;
    };
    try testing.expectEqual(@as(usize, 77), names.len);
    inline for (names, 0..) |name, i| {
        try testing.expectEqual(@as(u16, @intCast(i)), @intFromEnum(@field(Errno, name)));
    }
}

test "WasiCtx init and deinit" {
    var ctx = WasiCtx.init(testing.allocator, &.{ "prog", "arg1" }, &.{"A=1"});
    defer ctx.deinit();
    try testing.expectEqual(@as(usize, 2), ctx.args.len);
    try testing.expectEqualStrings("prog", ctx.args[0]);
    try testing.expectEqualStrings("A=1", ctx.environ[0]);
    try testing.expectEqual(@as(usize, 0), ctx.stdout.items.len);
    try testing.expect(ctx.exit_code == null);
}

test "hostFuncs order matches Fn enum" {
    var f = TestFixture.init();
    defer f.deinit();
    const funcs = hostFuncs(&f.w);
    const expected = [_]*const fn (HostCtx, []const Value, []Value) Error!void{
        argsGet,      argsSizesGet,     environGet, environSizesGet,
        clockResGet,  clockTimeGet,     fdClose,    fdFdstatGet,
        fdRead,       fdSeek,           fdTell,     fdWrite,
        fdPrestatGet, fdPrestatDirName, procExit,   randomGet,
        schedYield,
    };
    try testing.expectEqual(@as(usize, expected.len), funcs.len);
    for (expected, 0..) |fptr, i| {
        try testing.expectEqual(fptr, funcs[i].func);
    }
}

test "fd_fdstat_get writes fdstat layout" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try fdFdstatGet(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 0 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    // filetype(u8)@0=character_device(2), pad@1, flags(u16)@2=0, pad@4..8,
    // rights_base(u64)@8=all, rights_inheriting(u64)@16=all。
    try testing.expectEqual(@as(u8, 2), f.mem[0]);
    try testing.expectEqual(@as(u8, 0), f.mem[1]);
    try testing.expectEqual(@as(u8, 0), f.mem[2]);
    try testing.expectEqual(@as(u8, 0), f.mem[3]);
    try testing.expectEqual(@as(u8, 0), f.mem[4]);
    try testing.expectEqual(@as(u8, 0), f.mem[7]);
    try testing.expectEqual(std.math.maxInt(u64), try readU64(&f.mem, 8));
    try testing.expectEqual(std.math.maxInt(u64), try readU64(&f.mem, 16));
}

test "fd_write writes to stdout buffer" {
    var f = TestFixture.init();
    defer f.deinit();
    // iovs を mem[0..8] に置き、データ "hi\n" を mem[16..19] に置く。
    try writeU32(&f.mem, 0, 16); // iovec[0].buf
    try writeU32(&f.mem, 4, 3); // iovec[0].buf_len
    @memcpy(f.mem[16..19], "hi\n");
    var results: [1]Value = undefined;
    try fdWrite(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqualStrings("hi\n", f.w.stdout.items);
    try testing.expectEqual(@as(u32, 3), try readU32(&f.mem, 8)); // nwritten
}

test "fd_write to stderr and bad fd" {
    var f = TestFixture.init();
    defer f.deinit();
    try writeU32(&f.mem, 0, 16);
    try writeU32(&f.mem, 4, 1);
    f.mem[16] = 'x';
    var results: [1]Value = undefined;
    try fdWrite(f.ctx(), &.{ .{ .i32 = 2 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqualStrings("x", f.w.stderr.items);

    try fdWrite(f.ctx(), &.{ .{ .i32 = 9 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.badf)), results[0].i32);
}

test "args_sizes_get and args_get round-trip" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try argsSizesGet(f.ctx(), &.{.{ .i32 = 0 }}, &results);
    try testing.expectEqual(@as(u32, 2), try readU32(&f.mem, 0)); // argc
    try testing.expectEqual(@as(u32, 10), try readU32(&f.mem, 4)); // "prog\0" + "arg1\0"

    // argv 配列を mem[0..8]、バッファを mem[16..] に置く。
    try argsGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 16 } }, &results);
    try testing.expectEqual(@as(u32, 16), try readU32(&f.mem, 0)); // argv[0]
    try testing.expectEqual(@as(u32, 21), try readU32(&f.mem, 4)); // argv[1]
    try testing.expectEqualStrings("prog", f.mem[16..20]);
    try testing.expectEqualStrings("arg1", f.mem[21..25]);
}

test "environ_sizes_get and environ_get round-trip" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try environSizesGet(f.ctx(), &.{.{ .i32 = 0 }}, &results);
    try testing.expectEqual(@as(u32, 1), try readU32(&f.mem, 0));
    try testing.expectEqual(@as(u32, 4), try readU32(&f.mem, 4)); // "A=1\0"

    try environGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 16 } }, &results);
    try testing.expectEqual(@as(u32, 16), try readU32(&f.mem, 0));
    try testing.expectEqualStrings("A=1", f.mem[16..19]);
}

test "random_get fills the buffer" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try randomGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    // 32 バイトが全て 0 である確率は無視できるほど小さい。
    var all_zero = true;
    for (f.mem[0..32]) |b| {
        if (b != 0) all_zero = false;
    }
    try testing.expect(!all_zero);

    // 2 回目の呼び出しは別のシーケンスを返す（PRNG 状態が前進する）。
    const first = f.mem[0..32].*;
    try randomGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    try testing.expect(!std.mem.eql(u8, &first, f.mem[0..32]));
}

test "proc_exit sets exit code and signals ProcExit" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try testing.expectError(error.ProcExit, procExit(f.ctx(), &.{.{ .i32 = 42 }}, &results));
    try testing.expectEqual(@as(?u32, 42), f.w.exit_code);
}

test "out-of-bounds pointer traps" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    // iovs ポインタが境界外（mem.len = 256）。
    try testing.expectError(
        error.OutOfBoundsMemoryAccess,
        fdWrite(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 1000 }, .{ .i32 = 1 }, .{ .i32 = 0 } }, &results),
    );
}

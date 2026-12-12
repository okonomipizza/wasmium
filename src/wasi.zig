//! WASI preview1 (`wasi_snapshot_preview1`) の型と実行時状態。
//!
//! host 関数そのものは別途追加していく。ここでは仕様で定義される型
//! （errno 等）と、host 関数が `userdata` 経由で共有する `WasiCtx` を
//! 提供する。

const std = @import("std");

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

    pub fn init(alloc: std.mem.Allocator, args: []const []const u8, environ: []const []const u8) WasiCtx {
        return .{
            .alloc = alloc,
            .args = args,
            .environ = environ,
            .stdout = .empty,
            .stderr = .empty,
        };
    }

    pub fn deinit(self: *WasiCtx) void {
        self.stdout.deinit(self.alloc);
        self.stderr.deinit(self.alloc);
    }
};

// ---- テスト ----

const testing = std.testing;

test "errno values are sequential" {
    // 全 77 値を検証。この列挙値は ABI に見えるので、並びや番号の
    // 入れ替わり・欠落を完全一致で確認する。
    const fields = @typeInfo(Errno).@"enum".fields;
    try testing.expectEqual(@as(usize, 77), fields.len);
    inline for (fields, 0..) |f, i| {
        try testing.expectEqual(@as(u16, @intCast(i)), @intFromEnum(@field(Errno, f.name)));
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

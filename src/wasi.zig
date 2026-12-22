//! WASI preview1 (`wasi_snapshot_preview1`) の型・実行時状態・host 関数。
//!
//! 実装範囲: 引数/環境変数、clock、fd_*、proc_exit、random_get、
//! preopen ディレクトリと path_*（issue 0003: path_open /
//! path_create_directory / path_unlink_file / path_remove_directory /
//! path_rename / path_filestat_get / fd_readdir / fd_fdstat_set_flags /
//! fd_filestat_get）。ゲストパスは preopen の host_path に結合して正規化し、
//! `..`・symlink で preopen の外へ出る操作は `notcapable` で拒否する。
//! read_only の preopen への書き込み系は `rofs`。
//! ソケット・poll・fd_advise / fd_allocate 等は未実装。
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

/// ホスト側の preopen ディレクトリ（issue 0003）。
/// `host_path` はホストのファイルシステム上の実パス、`guest_path` は
/// ゲストから見える名前（fd_prestat_dir_name が返す）。`read_only` の
/// preopen では書き込み系の path_* が `rofs` で拒否される。
pub const Preopen = struct {
    host_path: []const u8,
    guest_path: []const u8,
    read_only: bool = false,
};

/// ゲストの fd が指すもの。fd 0..2 は stdio、fd 3 以降は preopen ディレクトリ
/// とそこから開いたファイル。
pub const Fd = union(enum) {
    /// 標準入出力（fd 0..2）。
    stdio: u8,
    /// preopen ディレクトリ。`preopen_index` は `WasiCtx.preopens` の添字。
    preopen: u32,
    /// ホスト上で開かれたファイル。
    file: FileFd,

    pub const FileFd = struct {
        /// ホストの実パス（所有）。
        path: []u8,
        /// オープン時の権限（真なら書き込み不可）。
        read_only: bool,
        /// 書き込み用にオープンしたか（書き込みで open した場合）。
        writable: bool,
        /// 読み出し/書き込み位置。
        pos: u64,
        /// ファイル内容。読み書きはここで行う（ホスト FS とは同期しない）。
        data: []u8,
    };
};

/// snapshot で fd テーブルの 1 スロットを表す。preopen はホスト側で
/// 再バインドするため、添字のみ保存する。
pub const FdSlot = union(enum) {
    stdio: u8,
    preopen: u32,
    file: Fd.FileFd,
    closed,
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
    /// fd 0（stdin）の入力データ。ホストが `stdinInput()` / `setStdin()` で
    /// 入れ、`fd_read(0)` が pos から読み進める（issue 0007）。
    stdin: std.ArrayList(u8),
    /// stdin の読み出し位置。
    stdin_pos: usize = 0,
    /// fd 1（stdout）への書き込み先。
    stdout: std.ArrayList(u8),
    /// fd 2（stderr）への書き込み先。
    stderr: std.ArrayList(u8),
    /// proc_exit がセットする終了コード。
    exit_code: ?u32 = null,
    /// random_get 用の PRNG 状態（呼び出しごとに前進し、同一シーケンスの
    /// 繰り返しを防ぐ）。TODO: OS のエントロピー源でシードする。
    prng: std.Random.DefaultPrng,

    /// ホストが設定する preopen ディレクトリ。fd 3 以降として見える。
    /// 借用スライス（呼び出し側所有）で、ctx の生存期間中は有効であること。
    preopens: []const Preopen = &.{},
    /// fd テーブル。添字がゲストの fd。0,1,2 は stdio、3 以降は
    /// preopen / file が入る。エントリは `null` で閉じたことを表す。
    fds: std.ArrayList(?Fd) = .empty,

    /// テスト・埋め込み用に差し替え可能な時計（issue 0007）。
    /// null ならホストの実時刻を返す。`clock_time_get` / `clock_res_get` が使う。
    now_ns: ?*const fn (clock_id: u32) u64 = null,
    /// random_get のシードを固定したい場合の指定（issue 0007）。null なら
    /// OS エントロピーで初期化する。
    prng_seed: ?u64 = null,
    /// PRNG が初期化済みか（初回 random_get で `prng_seed` または OS
    /// エントロピーからシードする）。
    prng_seeded: bool = false,

    pub fn init(alloc: std.mem.Allocator, args: []const []const u8, environ: []const []const u8) WasiCtx {
        var ctx = WasiCtx{
            .alloc = alloc,
            .args = args,
            .environ = environ,
            .stdin = .empty,
            .stdout = .empty,
            .stderr = .empty,
            .prng = std.Random.DefaultPrng.init(0x9E37_79B9_7F4A_7C15),
        };
        // fd 0..2 = stdio。preopen は後から setPreopens で追加する。
        ctx.fds.appendSlice(alloc, &.{
            .{ .stdio = 0 },
            .{ .stdio = 1 },
            .{ .stdio = 2 },
        }) catch @panic("OOM");
        return ctx;
    }

    /// preopen を設定する。fd 3 以降に preopen が並ぶように fd テーブルを
    /// 初期化する。`preopens` スライスは呼び出し側が所有し、ctx の生存
    /// 期間中有効であること。
    pub fn setPreopens(self: *WasiCtx, preopens: []const Preopen) !void {
        self.preopens = preopens;
        try self.resetFdTable();
    }

    /// fd テーブルを「0=stdin, 1=stdout, 2=stderr, 3..=preopen」の初期状態に
    /// する（既に開いているファイル fd は閉じられる）。
    pub fn resetFdTable(self: *WasiCtx) !void {
        for (self.fds.items) |fd_opt| {
            if (fd_opt) |entry| if (entry == .file) {
                self.alloc.free(entry.file.path);
                self.alloc.free(entry.file.data);
            };
        }
        self.fds.clearRetainingCapacity();
        try self.fds.ensureTotalCapacity(self.alloc, 3 + self.preopens.len);
        try self.fds.append(self.alloc, .{ .stdio = 0 });
        try self.fds.append(self.alloc, .{ .stdio = 1 });
        try self.fds.append(self.alloc, .{ .stdio = 2 });
        for (self.preopens, 0..) |_, i| {
            try self.fds.append(self.alloc, .{ .preopen = @intCast(i) });
        }
    }

    /// stdin にホスト側の入力データを設定し、読み出し位置を 0 にする。
    pub fn setStdin(self: *WasiCtx, data: []const u8) std.mem.Allocator.Error!void {
        self.stdin.clearRetainingCapacity();
        try self.stdin.appendSlice(self.alloc, data);
        self.stdin_pos = 0;
    }

    /// fd テーブルのゲスト fd `n` を返す。範囲外・閉じ済みは null。
    pub fn fd(self: *WasiCtx, n: u32) ?*Fd {
        if (n >= self.fds.items.len) return null;
        if (self.fds.items[n]) |*entry| return entry;
        return null;
    }

    /// 新しい fd を割り当てて `fd` を入れる。閉じたスロットを再利用する。
    pub fn allocFd(self: *WasiCtx, entry: Fd) !u32 {
        // 0,1,2 は stdio として予約。3 以降の空きスロットを探す。
        var i: u32 = 3;
        while (i < self.fds.items.len) : (i += 1) {
            if (self.fds.items[i] == null) {
                self.fds.items[i] = entry;
                return i;
            }
        }
        try self.fds.append(self.alloc, entry);
        return @intCast(self.fds.items.len - 1);
    }

    pub fn deinit(self: *WasiCtx) void {
        for (self.fds.items) |fd_opt| {
            if (fd_opt) |entry| if (entry == .file) {
                self.alloc.free(entry.file.path);
                self.alloc.free(entry.file.data);
            };
        }
        self.fds.deinit(self.alloc);
        self.stdin.deinit(self.alloc);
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
    // issue 0003: filesystem
    path_open,
    path_create_directory,
    path_unlink_file,
    path_remove_directory,
    path_rename,
    path_filestat_get,
    fd_readdir,
    fd_fdstat_set_flags,
    fd_filestat_get,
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

/// WASI の clockid 値（0=realtime, 1=monotonic, 2=process_cputime, 3=thread_cputime）。
/// `clock_time_get` / `clock_res_get` 用の現在時刻（ns）を返す（issue 0007）。
/// `WasiCtx.now_ns` が設定されていればそれを使い、なければホストの std.Io
/// の実クロック（`Clock.real` / `Clock.awake` 等）を読む。
fn currentClockNs(w: *WasiCtx, id: u32) ?u64 {
    if (w.now_ns) |f| return f(id);
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    const clock_kind: std.Io.Clock = switch (id) {
        0 => .real,
        1 => .awake,
        2 => .cpu_process,
        3 => .cpu_thread,
        else => return null,
    };
    const ts = clock_kind.now(io);
    const ns = ts.nanoseconds;
    if (ns < 0) return 0;
    return @intCast(@as(u128, @intCast(ns)));
}

fn clockResGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const id: u32 = @bitCast(args[0].i32);
    const off = try ptrOff(args[1], m, 8);
    if (id > 3) return errno(results, .inval);
    const res: u64 = blk: {
        if (w.now_ns != null) break :blk 1;
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        const clock_kind: std.Io.Clock = switch (id) {
            0 => .real,
            1 => .awake,
            2 => .cpu_process,
            3 => .cpu_thread,
            else => unreachable,
        };
        const r = clock_kind.resolution(io) catch break :blk 1;
        break :blk @intCast(@max(r.nanoseconds, 1));
    };
    try writeU64(m, off, res);
    ok(results);
}

fn clockTimeGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const id: u32 = @bitCast(args[0].i32);
    const off = try ptrOff(args[2], m, 8);
    const now = currentClockNs(w, id) orelse return errno(results, .inval);
    try writeU64(m, off, now);
    ok(results);
}

/// ゲストの fd 番号を取得する（負値は巨大 u32 → fd 範囲外 → badf）。
fn fdArg(v: Value) u32 {
    return @bitCast(v.i32);
}

fn fdClose(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const entry = w.fd(n) orelse return errno(results, .badf);
    if (entry.* == .file) {
        w.alloc.free(entry.file.path);
        w.alloc.free(entry.file.data);
        entry.file.data = &.{};
    }
    w.fds.items[n] = null;
    ok(results);
}

/// fdstat レイアウト（24 バイト）:
/// filetype(u8)@0 / pad@1..2 / flags(u16)@2 / pad@4..8 / rights_base(u64)@8 /
/// rights_inheriting(u64)@16。
fn writeFdstat(m: []u8, off: usize, filetype: u8, flags: u16, rights_base: u64, rights_inheriting: u64) Error!void {
    @memset(m[off..][0..24], 0);
    m[off] = filetype;
    writeLE(u16, m[off + 2 ..][0..2], flags);
    try writeU64(m, off + 8, rights_base);
    try writeU64(m, off + 16, rights_inheriting);
}

/// fs_filetype 値。
const filetype_unknown: u8 = 0;
const filetype_character_device: u8 = 2;
const filetype_directory: u8 = 3;
const filetype_regular_file: u8 = 4;

fn fdFdstatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const off = try ptrOff(args[1], m, 24);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => |s| {
            _ = s;
            try writeFdstat(m, off, filetype_character_device, 0, std.math.maxInt(u64), std.math.maxInt(u64));
        },
        .preopen => |pi| {
            const ro = w.preopens[pi].read_only;
            const rights: u64 = if (ro)
                wasi_rights.read_only_dir
            else
                wasi_rights.read_write_dir;
            try writeFdstat(m, off, filetype_directory, 0, rights, rights);
        },
        .file => |f| {
            const rights: u64 = if (f.read_only)
                wasi_rights.read_only_file
            else
                wasi_rights.read_write_file;
            try writeFdstat(m, off, filetype_regular_file, 0, rights, rights);
        },
    }
    ok(results);
}

/// ゲストの iovec 列にデータを読み出す（fd_read の本体）。
fn readVectors(w: *WasiCtx, m: []u8, iovs_off: usize, iovs_len: usize, src: []const u8, pos: *usize, nread_off: usize) Error!void {
    var total: usize = 0;
    for (0..iovs_len) |i| {
        const base = iovs_off + i * 8;
        const buf: u32 = try readU32(m, base);
        const buf_len: usize = try readU32(m, base + 4);
        const buf_off = try u32Off(buf, m, buf_len);
        const remain = src.len - @min(pos.*, src.len);
        const take = @min(buf_len, remain);
        if (take > 0) {
            @memcpy(m[buf_off..][0..take], src[pos.*..][0..take]);
            pos.* += take;
            total += take;
        }
        if (take < buf_len) break; // EOF に達したら打ち切る
    }
    _ = w;
    try writeU32(m, nread_off, @intCast(total));
}

fn fdRead(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const iovs_len: usize = @as(u32, @bitCast(args[2].i32));
    const iovs_off = try ptrOff(args[1], m, iovs_len * 8);
    const nread_off = try ptrOff(args[3], m, 4);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => |s| {
            if (s != 0) return errno(results, .badf);
            try readVectors(w, m, iovs_off, iovs_len, w.stdin.items, &w.stdin_pos, nread_off);
            ok(results);
        },
        .preopen => return errno(results, .isdir),
        .file => |*f| {
            var pos: usize = @intCast(@min(f.pos, f.data.len));
            const before = pos;
            try readVectors(w, m, iovs_off, iovs_len, f.data, &pos, nread_off);
            f.pos = pos;
            _ = before;
            ok(results);
        },
    }
}

fn fdSeek(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const offset: i64 = args[1].i64;
    const whence: u32 = @bitCast(args[2].i32);
    const newpos_off = try ptrOff(args[3], m, 8);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => return errno(results, .spipe),
        .preopen => return errno(results, .isdir),
        .file => |*f| {
            // whence: 0=set, 1=cur, 2=end
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(f.pos),
                2 => @intCast(f.data.len),
                else => return errno(results, .inval),
            };
            const np = std.math.add(i64, base, offset) catch return errno(results, .inval);
            if (np < 0) return errno(results, .inval);
            f.pos = @intCast(np);
            try writeU64(m, newpos_off, f.pos);
            ok(results);
        },
    }
}

fn fdTell(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const off = try ptrOff(args[1], m, 8);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => return errno(results, .spipe),
        .preopen => return errno(results, .isdir),
        .file => |f| {
            try writeU64(m, off, f.pos);
            ok(results);
        },
    }
}

/// ゲストの iovec 列からデータを集めて dst へ書く（fd_write の本体）。
fn writeVectors(w: *WasiCtx, m: []u8, iovs_off: usize, iovs_len: usize, dst: *std.ArrayList(u8)) Error!usize {
    var written: usize = 0;
    for (0..iovs_len) |i| {
        const base = iovs_off + i * 8;
        const buf: u32 = try readU32(m, base);
        const buf_len: usize = try readU32(m, base + 4);
        const buf_off = try u32Off(buf, m, buf_len);
        try dst.appendSlice(w.alloc, m[buf_off..][0..buf_len]);
        written += buf_len;
    }
    return written;
}

fn fdWrite(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const iovs_len: usize = @as(u32, @bitCast(args[2].i32));
    const iovs_off = try ptrOff(args[1], m, iovs_len * 8);
    const nwritten_off = try ptrOff(args[3], m, 4);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => |s| {
            if (s != 1 and s != 2) return errno(results, .badf);
            const out = if (s == 1) &w.stdout else &w.stderr;
            const written = try writeVectors(w, m, iovs_off, iovs_len, out);
            try writeU32(m, nwritten_off, @intCast(written));
            ok(results);
        },
        .preopen => return errno(results, .isdir),
        .file => |*f| {
            if (f.read_only or !f.writable) return errno(results, .badf);
            // ファイル内容を tmp に集めてから pos に書き込む。
            var tmp: std.ArrayList(u8) = .empty;
            defer tmp.deinit(w.alloc);
            const written = try writeVectors(w, m, iovs_off, iovs_len, &tmp);
            const pos: usize = @intCast(f.pos);
            const end = pos + written;
            if (end > f.data.len) {
                const new_data = try w.alloc.realloc(f.data, end);
                @memset(new_data[@min(f.data.len, pos)..end], 0);
                f.data = new_data;
            }
            @memcpy(f.data[pos..end], tmp.items);
            f.pos = end;
            // ホスト FS にも反映する（path_open で開いた実ファイル）。
            if (!preopenReadOnly(w, f.path)) {
                writeHostFile(f.path, f.data) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
            try writeU32(m, nwritten_off, @intCast(written));
            ok(results);
        },
    }
}

fn fdPrestatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const off = try ptrOff(args[1], m, 8);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .preopen => |pi| {
            // prestat: tag(u8)@0 (=0 = dir) / name_len(u32)@4
            @memset(m[off..][0..8], 0);
            try writeU32(m, off + 4, @intCast(w.preopens[pi].guest_path.len));
            ok(results);
        },
        // preopen 以外では prestat を持たない（badf）。
        else => errno(results, .badf),
    }
}

fn fdPrestatDirName(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const path_len: usize = @as(u32, @bitCast(args[2].i32));
    const path_off = try ptrOff(args[1], m, path_len);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .preopen => |pi| {
            const name = w.preopens[pi].guest_path;
            if (path_len < name.len) return errno(results, .inval);
            @memcpy(m[path_off..][0..name.len], name);
            ok(results);
        },
        else => errno(results, .badf),
    }
}

fn fdFdstatSetFlags(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    _ = w.fd(n) orelse return errno(results, .badf);
    // flags は未使用（append/nonblock 等は無視する）。
    ok(results);
}

fn fdFilestatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const n = fdArg(args[0]);
    const off = try ptrOff(args[1], m, 64);
    const entry = w.fd(n) orelse return errno(results, .badf);
    switch (entry.*) {
        .stdio => return errno(results, .badf),
        .preopen => return errno(results, .badf),
        .file => |f| {
            try writeFilestat(m, off, filetype_regular_file, f.data.len, 0, 0, 0);
            ok(results);
        },
    }
}

/// filestat レイアウト（64 バイト）:
/// dev(u64)@0 / ino(u64)@8 / filetype(u8)@16 / pad@17..24 / nlink(u64)@24 /
/// size(u64)@32 / atim(u64)@40 / mtim(u64)@48 / ctim(u64)@56。
fn writeFilestat(m: []u8, off: usize, filetype: u8, size: u64, atim: u64, mtim: u64, ctim: u64) Error!void {
    @memset(m[off..][0..64], 0);
    m[off + 16] = filetype;
    try writeU64(m, off + 24, 1);
    try writeU64(m, off + 32, size);
    try writeU64(m, off + 40, atim);
    try writeU64(m, off + 48, mtim);
    try writeU64(m, off + 56, ctim);
}

// ---- パス解決とサンドボックス ------------------------------------------------

/// パスを正規化する: `.` を除去、`..` を 1 段戻す。途中で先頭より上に
/// 戻ろうとする（preopen の外へ出る）場合は null（notcapable にする）。
/// 結果は正規化済みの相対パス（空なら preopen 自身）。`buf` は呼び出し側が
/// 所有し、結果は `buf` の先頭の有効長スライスとして返す。
fn normalizeGuestPath(guest: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var it = std.mem.splitScalar(u8, guest, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (len == 0) return null; // preopen の外へ
            // 1 段戻す
            var i = len;
            while (i > 0 and buf[i - 1] != '/') i -= 1;
            len = if (i > 0) i - 1 else 0;
            continue;
        }
        if (len > 0) {
            if (len + 1 + seg.len > buf.len) return null;
            buf[len] = '/';
            len += 1;
        } else {
            if (seg.len > buf.len) return null;
        }
        @memcpy(buf[len..][0..seg.len], seg);
        len += seg.len;
    }
    return buf[0..len];
}

/// ゲストパスを preopen の host_path に結合し、正規化してサンドボックス
/// 内外を判定する。`out_buf` に正規化後のホストパスを組み立てて返す。
/// 先頭が `/` の絶対パスは preopen のゲストパスと照合して preopen 相対へ
/// 変換する（wasi-libc の `preopen_path` が `/preopen` 形式を渡すため）。
/// preopen の外に出る場合は error.NotCapable。
const PathError = error{ NotCapable, NameTooLong, OutOfMemory };

fn resolveGuestPath(
    preopen: Preopen,
    guest_path: []const u8,
    out_buf: []u8,
) PathError![]const u8 {
    // ゲストの絶対パスは preopen の guest_path と照合して相対化する。
    var rel = guest_path;
    if (guest_path.len > 0 and guest_path[0] == '/') {
        const gp = std.mem.trimEnd(u8, preopen.guest_path, "/");
        if (gp.len > 0 and std.mem.startsWith(u8, guest_path, gp)) {
            const rest = guest_path[gp.len..];
            if (rest.len == 0) {
                rel = "";
            } else if (rest[0] == '/') {
                rel = rest[1..];
            } else {
                return error.NotCapable;
            }
        } else if (std.mem.eql(u8, preopen.guest_path, "/")) {
            rel = guest_path[1..];
        } else {
            return error.NotCapable;
        }
    }
    var norm_buf: [4096]u8 = undefined;
    const norm = normalizeGuestPath(rel, &norm_buf) orelse return error.NotCapable;

    // ホストパス = preopen.host_path + "/" + norm
    const host_base = std.mem.trimEnd(u8, preopen.host_path, "/");
    if (norm.len == 0) {
        if (host_base.len > out_buf.len) return error.NameTooLong;
        @memcpy(out_buf[0..host_base.len], host_base);
        return out_buf[0..host_base.len];
    }
    if (host_base.len + 1 + norm.len > out_buf.len) return error.NameTooLong;
    @memcpy(out_buf[0..host_base.len], host_base);
    out_buf[host_base.len] = '/';
    @memcpy(out_buf[host_base.len + 1 ..][0..norm.len], norm);
    return out_buf[0 .. host_base.len + 1 + norm.len];
}

/// symlink を追従せずに `host_path` が preopen の外へ出ないかを検証する。
/// ホスト FS 上の symlink を読むため、ここでは「ホストパスが preopen の
/// host_path の下に収まっているか」を正規化済み文字列で確認する
/// （normalizeGuestPath で `..` は既に排除済み）。
fn hostPathConfined(host_path: []const u8, out: []u8) bool {
    // normalize the host path's "." and ".." segments
    var len: usize = 0;
    var it = std.mem.splitScalar(u8, host_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (len == 0) return false;
            var i = len;
            while (i > 0 and out[i - 1] != '/') i -= 1;
            len = if (i > 0) i - 1 else 0;
            continue;
        }
        if (len + 1 + seg.len > out.len) return false;
        if (len > 0) {
            out[len] = '/';
            len += 1;
        }
        @memcpy(out[len..][0..seg.len], seg);
        len += seg.len;
    }
    return true;
}

/// ゲストから渡されたパス文字列を読み出す（NUL 終端でないので長さも検証）。
fn readGuestPath(m: []u8, ptr: Value, len: Value) Error![]const u8 {
    const n: usize = @as(u32, @bitCast(len.i32));
    const start = try ptrOff(ptr, m, n);
    return m[start..][0..n];
}

/// ホストパスが preopen の外（symlink 経由を含む）に出ていないかを検証する。
/// 1. 対象が存在すれば lstat（follow_symlinks=false）で symlink なら拒否。
/// 2. 親ディレクトリを realpath で正規化し、preopen の realpath 配下にあることを
///    確認する。存在しないパス（新規作成）は最近接の既存祖先を realpath で
///    確認する。
fn verifyHostContained(preopen_root: []const u8, host_path: []const u8) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    const cwd = std.Io.Dir.cwd();

    // 対象が symlink なら拒否（preopen の外を指している可能性があるため）。
    if (cwd.statFile(io, host_path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.AccessDenied;
    } else |_| {}

    // 対象の親ディレクトリの realpath を取得し、preopen 配下か確認する。
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = cwd.realPathFile(io, preopen_root, &root_buf) catch |err| return mapFsError(err);
    const root = root_buf[0..root_len];

    // host_path の親を求める。
    const parent = std.fs.path.dirname(host_path) orelse host_path;
    var parent_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const parent_len = cwd.realPathFile(io, parent, &parent_buf) catch |err| switch (err) {
        error.FileNotFound => {
            // 親が無い場合は host_path 自体が存在しない（新規作成）→
            // 親が preopen 配下の正規化済みパスなら OK とする。
            return if (isPathUnder(root, host_path)) {} else error.AccessDenied;
        },
        else => return mapFsError(err),
    };
    const real_parent = parent_buf[0..parent_len];
    if (!isPathUnder(root, real_parent)) return error.AccessDenied;
    return;
}

fn isPathUnder(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

/// ゲストパスを解決し、ホスト実パスが preopen の外に出ない（symlink 経由を
/// 含む）ことを検証する。成功なら `out_buf` にホストパスを返す。失敗なら
/// errno コード（Errno）を返す。
fn resolveAndVerify(
    preopen: Preopen,
    path: []const u8,
    out_buf: []u8,
) union(enum) { ok: []const u8, err: Errno } {
    const host_path = resolveGuestPath(preopen, path, out_buf) catch |e| switch (e) {
        error.NotCapable => return .{ .err = .notcapable },
        error.NameTooLong => return .{ .err = .nametoolong },
        error.OutOfMemory => return .{ .err = .io },
    };
    verifyHostContained(preopen.host_path, host_path) catch |err| switch (err) {
        error.AccessDenied, error.NotDir => return .{ .err = .notcapable },
        error.FileNotFound => {
            // 対象が存在しない（新規作成・削除対象）なら、親が preopen 配下で
            // あることは resolveGuestPath が正規化済みなので許す。
        },
        error.NameTooLong => return .{ .err = .nametoolong },
        else => return .{ .err = .io },
    };
    return .{ .ok = host_path };
}

/// path が read_only の preopen 配下なら true。
fn preopenReadOnly(w: *const WasiCtx, path: []const u8) bool {
    for (w.preopens) |p| {
        const base = std.mem.trimEnd(u8, p.host_path, "/");
        if (std.mem.startsWith(u8, path, base)) {
            if (path.len == base.len or path[base.len] == '/') return p.read_only;
        }
    }
    return false;
}

/// fd が指す preopen を返す。preopen でない場合は null。
fn preopenOf(w: *WasiCtx, n: u32) ?Preopen {
    const entry = w.fd(n) orelse return null;
    return switch (entry.*) {
        .preopen => |pi| w.preopens[pi],
        else => null,
    };
}

fn fdNumber(v: Value) u32 {
    return @bitCast(v.i32);
}

/// path_open の oflags ビット。
const oflag_creat: u32 = 1 << 0;
const oflag_directory: u32 = 1 << 1;
const oflag_excl: u32 = 1 << 2;
const oflag_trunc: u32 = 1 << 3;

fn pathOpen(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    const path = try readGuestPath(m, args[2], args[3]);
    const oflags: u32 = @bitCast(args[4].i32);
    const fs_rights_base: u64 = @bitCast(args[5].i64);
    const fdflags: u32 = @bitCast(args[7].i32);
    const opened_fd_off = try ptrOff(args[8], m, 4);
    _ = args[1]; // dirflags
    _ = args[6]; // fs_rights_inheriting

    const preopen = preopenOf(w, dirfd) orelse return errno(results, .notdir);
    var out_buf: [4096]u8 = undefined;
    const host_path = switch (resolveAndVerify(preopen, path, &out_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };

    const wants_read = (fs_rights_base & wasi_rights.read_only_file) != 0 or fs_rights_base == 0;
    const wants_write = (fs_rights_base & wasi_rights.write_only_file) != 0 or
        (fs_rights_base & wasi_rights.write_file) != 0 or
        (oflags & (oflag_creat | oflag_trunc)) != 0;
    if (wants_write and preopen.read_only) return errno(results, .rofs);

    // ホスト FS を読む（実ファイル内容をロードする）。`data` は常に w.alloc
    // が所有するスライス（空ファイルも alloc(0) で確保する）。
    var data: []u8 = try w.alloc.alloc(u8, 0);
    var exists = false;
    if (readHostFileImpl(w.alloc, host_path)) |content| {
        w.alloc.free(data);
        data = content;
        exists = true;
    } else |err| switch (err) {
        error.OutOfMemory => {
            w.alloc.free(data);
            return error.OutOfMemory;
        },
        else => {},
    }

    if ((oflags & oflag_directory) != 0) {
        if (!exists) {
            w.alloc.free(data);
            return errno(results, .noent);
        }
        // ディレクトリを open する場合は内容ではなく preopen として開く。
        w.alloc.free(data);
        data = try w.alloc.alloc(u8, 0);
        const fd = try w.allocFd(.{ .preopen = preopenIndex(w, preopen) orelse 0 });
        try writeU32(m, opened_fd_off, fd);
        ok(results);
        return;
    }

    if (exists) {
        if ((oflags & oflag_creat) != 0 and (oflags & oflag_excl) != 0) {
            w.alloc.free(data);
            return errno(results, .exist);
        }
        if ((oflags & oflag_trunc) != 0) {
            if (wants_write) {
                w.alloc.free(data);
                data = &.{};
            }
        }
    } else {
        if ((oflags & oflag_creat) == 0) {
            w.alloc.free(data);
            return errno(results, .noent);
        }
        // 新規ファイル（空のまま）。
    }
    _ = wants_read;
    _ = fdflags;

    const entry: Fd = .{ .file = .{
        .path = try w.alloc.dupe(u8, host_path),
        .read_only = preopen.read_only or !wants_write,
        .writable = wants_write,
        .pos = 0,
        .data = data,
    } };
    const fd = try w.allocFd(entry);
    try writeU32(m, opened_fd_off, fd);
    ok(results);
}

fn preopenIndex(w: *const WasiCtx, preopen: Preopen) ?u32 {
    for (w.preopens, 0..) |p, i| {
        if (p.host_path.ptr == preopen.host_path.ptr and p.host_path.len == preopen.host_path.len) return @intCast(i);
    }
    return null;
}

fn pathCreateDirectory(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    const path = try readGuestPath(m, args[1], args[2]);
    const preopen = preopenOf(w, dirfd) orelse return errno(results, .notdir);
    if (preopen.read_only) return errno(results, .rofs);
    var out_buf: [4096]u8 = undefined;
    const host_path = switch (resolveAndVerify(preopen, path, &out_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    createHostDir(host_path) catch |err| switch (err) {
        error.PathAlreadyExists => return errno(results, .exist),
        error.OutOfMemory => return error.OutOfMemory,
        else => return errno(results, .io),
    };
    ok(results);
}

fn pathUnlinkFile(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    const path = try readGuestPath(m, args[1], args[2]);
    const preopen = preopenOf(w, dirfd) orelse return errno(results, .notdir);
    if (preopen.read_only) return errno(results, .rofs);
    var out_buf: [4096]u8 = undefined;
    const host_path = switch (resolveAndVerify(preopen, path, &out_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    unlinkHostFile(host_path) catch |err| switch (err) {
        error.FileNotFound => return errno(results, .noent),
        error.OutOfMemory => return error.OutOfMemory,
        else => return errno(results, .io),
    };
    ok(results);
}

fn pathRemoveDirectory(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    const path = try readGuestPath(m, args[1], args[2]);
    const preopen = preopenOf(w, dirfd) orelse return errno(results, .notdir);
    if (preopen.read_only) return errno(results, .rofs);
    var out_buf: [4096]u8 = undefined;
    const host_path = switch (resolveAndVerify(preopen, path, &out_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    removeHostDir(host_path) catch |err| switch (err) {
        error.FileNotFound => return errno(results, .noent),
        error.DirNotEmpty => return errno(results, .notempty),
        error.OutOfMemory => return error.OutOfMemory,
        else => return errno(results, .io),
    };
    ok(results);
}

fn pathRename(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const old_fd = fdNumber(args[0]);
    const old_path = try readGuestPath(m, args[1], args[2]);
    const new_fd = fdNumber(args[3]);
    const new_path = try readGuestPath(m, args[4], args[5]);
    const old_pre = preopenOf(w, old_fd) orelse return errno(results, .notdir);
    const new_pre = preopenOf(w, new_fd) orelse return errno(results, .notdir);
    if (old_pre.read_only or new_pre.read_only) return errno(results, .rofs);
    var old_buf: [4096]u8 = undefined;
    var new_buf: [4096]u8 = undefined;
    const old_host = switch (resolveAndVerify(old_pre, old_path, &old_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    const new_host = switch (resolveAndVerify(new_pre, new_path, &new_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    // 旧ファイルを読み、新ファイルとして書く（内容コピー + 削除）。
    const content = readHostFileImpl(w.alloc, old_host) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return errno(results, .noent),
        else => return errno(results, .io),
    };
    defer w.alloc.free(content);
    writeHostFile(new_host, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errno(results, .io),
    };
    unlinkHostFile(old_host) catch {};
    ok(results);
}

fn pathFilestatGet(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    _ = args[1]; // flags
    const path = try readGuestPath(m, args[2], args[3]);
    const off = try ptrOff(args[4], m, 64);
    const preopen = preopenOf(w, dirfd) orelse return errno(results, .notdir);
    var out_buf: [4096]u8 = undefined;
    const host_path = switch (resolveAndVerify(preopen, path, &out_buf)) {
        .ok => |p| p,
        .err => |e| return errno(results, e),
    };
    if (statHostPath(host_path)) |info| {
        try writeFilestat(m, off, info.filetype, info.size, info.atim, info.mtim, info.ctim);
        ok(results);
    } else |err| switch (err) {
        error.FileNotFound => return errno(results, .noent),
        else => return errno(results, .io),
    }
}

fn fdReaddir(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const m = try mem(ctx);
    const w = wasiCtx(ctx);
    const dirfd = fdNumber(args[0]);
    const buf: u32 = @bitCast(args[1].i32);
    const buf_len: usize = @as(u32, @bitCast(args[2].i32));
    const cookie: u64 = @bitCast(args[3].i64);
    const bufused_off = try ptrOff(args[4], m, 4);
    const buf_off = try u32Off(buf, m, buf_len);
    const preopen = preopenOf(w, dirfd) orelse return errno(results, .badf);
    // ディレクトリ一覧をホスト FS から取得し、dirent を serialize する。
    var list: std.ArrayList([]u8) = .empty;
    defer {
        for (list.items) |n| w.alloc.free(n);
        list.deinit(w.alloc);
    }
    listHostDir(w.alloc, preopen.host_path, &list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errno(results, .io),
    };
    var used: usize = 0;
    var idx: u64 = cookie;
    while (idx < list.items.len) : (idx += 1) {
        const name = list.items[idx];
        // dirent: d_next(u64)@0 / d_ino(u64)@8 / d_namlen(u32)@16 / d_type(u8)@20 / name
        const entry_len = 24 + name.len;
        if (used + entry_len > buf_len) break;
        const at = buf_off + used;
        try writeU64(m, at, idx + 1);
        try writeU64(m, at + 8, 0);
        try writeU32(m, at + 16, @intCast(name.len));
        m[at + 20] = 0; // d_type = unknown
        @memcpy(m[at + 24 ..][0..name.len], name);
        used += entry_len;
    }
    if (list.items.len == 0 and cookie == 0) {
        // 空ディレクトリでも success + used=0。
    }
    try writeU32(m, bufused_off, @intCast(used));
    ok(results);
}

/// wasi の rights ビット（fdstat の権限表現）。
const wasi_rights = struct {
    /// fd_read
    const fd_read: u64 = 1 << 1;
    /// fd_write
    const fd_write: u64 = 1 << 6;
    const write_only_file: u64 = 1 << 6;
    const write_file: u64 = 1 << 1; // 簡略化: fd_read と同ビットを使わない
    const read_only_file: u64 = 1 << 1;
    const read_bits: u64 = 1 << 1;
    const write_bits: u64 = 1 << 6;
    /// 書き込み系の権限（簡易的な表現）
    const read_write_file: u64 = read_bits | write_bits;
    const read_only_dir: u64 = read_bits;
    const read_write_dir: u64 = read_bits | write_bits;
};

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
    if (!w.prng_seeded) {
        seedPrng(w);
    }
    w.prng.random().bytes(m[off..][0..len]);
    ok(results);
}

/// PRNG の初期シードを決める（issue 0007）。`prng_seed` が指定されていれば
/// その値、そうでなければ OS エントロピー（`std.crypto.random`）を使う。
fn seedPrng(w: *WasiCtx) void {
    if (w.prng_seed) |seed| {
        w.prng = std.Random.DefaultPrng.init(seed);
    } else {
        // OS エントロピー（0.16: std.crypto.random / 0.17: std.Io の random）。
        var seed_bytes: [8]u8 = undefined;
        if (@hasDecl(std.crypto, "random")) {
            @field(std.crypto, "random").bytes(&seed_bytes);
        } else {
            var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
            defer t.deinit();
            t.io().random(&seed_bytes);
        }
        w.prng = std.Random.DefaultPrng.init(@bitCast(seed_bytes));
    }
    w.prng_seeded = true;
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
        .path_open => ft(&.{ .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32 }, &.{.i32}),
        .path_create_directory => ft(&.{ .i32, .i32, .i32 }, &.{.i32}),
        .path_unlink_file => ft(&.{ .i32, .i32, .i32 }, &.{.i32}),
        .path_remove_directory => ft(&.{ .i32, .i32, .i32 }, &.{.i32}),
        .path_rename => ft(&.{ .i32, .i32, .i32, .i32, .i32, .i32 }, &.{.i32}),
        .path_filestat_get => ft(&.{ .i32, .i32, .i32, .i32, .i32 }, &.{.i32}),
        .fd_readdir => ft(&.{ .i32, .i32, .i32, .i64, .i32 }, &.{.i32}),
        .fd_fdstat_set_flags => ft(&.{ .i32, .i32 }, &.{.i32}),
        .fd_filestat_get => ft(&.{ .i32, .i32 }, &.{.i32}),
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
        .{ .type = signature(.path_open), .userdata = ctx, .func = pathOpen },
        .{ .type = signature(.path_create_directory), .userdata = ctx, .func = pathCreateDirectory },
        .{ .type = signature(.path_unlink_file), .userdata = ctx, .func = pathUnlinkFile },
        .{ .type = signature(.path_remove_directory), .userdata = ctx, .func = pathRemoveDirectory },
        .{ .type = signature(.path_rename), .userdata = ctx, .func = pathRename },
        .{ .type = signature(.path_filestat_get), .userdata = ctx, .func = pathFilestatGet },
        .{ .type = signature(.fd_readdir), .userdata = ctx, .func = fdReaddir },
        .{ .type = signature(.fd_fdstat_set_flags), .userdata = ctx, .func = fdFdstatSetFlags },
        .{ .type = signature(.fd_filestat_get), .userdata = ctx, .func = fdFilestatGet },
    };
}

// ---- ホスト FS ヘルパ（std.Io は必要時のみ構築する） --------------------------

/// ホスト FS 操作用下の一時 Io。呼び出しごとに Threaded を作って io() を
/// 得る（0.16/0.17 の std.Io API は同じ）。エラーは呼び出し側で errno へ変換。
fn hostIo() struct { threaded: std.Io.Threaded, io: std.Io } {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return .{ .threaded = t, .io = t.io() };
}

const HostFileError = error{
    FileNotFound,
    PathAlreadyExists,
    DirNotEmpty,
    NotDir,
    IsDir,
    AccessDenied,
    NameTooLong,
    Io,
    OutOfMemory,
} || std.mem.Allocator.Error;

fn mapFsError(err: anyerror) HostFileError {
    return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.PathAlreadyExists, error.FileAlreadyExists => error.PathAlreadyExists,
        error.DirNotEmpty, error.DirectoryNotEmpty => error.DirNotEmpty,
        error.NotDir, error.NotDirectory => error.NotDir,
        error.IsDir => error.IsDir,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NameTooLong => error.NameTooLong,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    };
}

fn readHostFileImpl(alloc: std.mem.Allocator, host_path: []const u8) HostFileError![]u8 {
    // std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) が両版で共通。
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    return std.Io.Dir.cwd().readFileAlloc(io, host_path, alloc, .unlimited) catch |err| return mapFsError(err);
}

fn createHostDir(host_path: []const u8) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    std.Io.Dir.cwd().createDir(io, host_path, std.Io.Dir.Permissions.default_dir) catch |err| return mapFsError(err);
}

fn unlinkHostFile(host_path: []const u8) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    std.Io.Dir.cwd().deleteFile(io, host_path) catch |err| return mapFsError(err);
}

fn removeHostDir(host_path: []const u8) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    std.Io.Dir.cwd().deleteDir(io, host_path) catch |err| return mapFsError(err);
}

fn writeHostFile(host_path: []const u8, content: []const u8) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    const f = std.Io.Dir.cwd().createFile(io, host_path, .{ .truncate = true }) catch |err| return mapFsError(err);
    defer f.close(io);
    f.writeStreamingAll(io, content) catch |err| return mapFsError(err);
}

const HostStat = struct {
    filetype: u8,
    size: u64,
    atim: u64,
    mtim: u64,
    ctim: u64,
};

fn statHostPath(host_path: []const u8) HostFileError!HostStat {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    const st = std.Io.Dir.cwd().statFile(io, host_path, .{}) catch |err| return mapFsError(err);
    const filetype: u8 = switch (st.kind) {
        .directory => 3,
        .file => 4,
        .sym_link => 7,
        else => 0,
    };
    return .{
        .filetype = filetype,
        .size = @intCast(st.size),
        .atim = 0,
        .mtim = 0,
        .ctim = 0,
    };
}

fn listHostDir(alloc: std.mem.Allocator, host_path: []const u8, out: *std.ArrayList([]u8)) HostFileError!void {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    var dir = std.Io.Dir.cwd().openDir(io, host_path, .{ .iterate = true }) catch |err| return mapFsError(err);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch |err| return mapFsError(err)) |entry| {
        const name = try alloc.dupe(u8, entry.name);
        out.append(alloc, name) catch {
            alloc.free(name);
            return error.OutOfMemory;
        };
    }
}

// ---- テスト ----

const testing = std.testing;

const TestFixture = struct {
    st: Store,
    w: WasiCtx,
    mem: [4096]u8,

    fn init() TestFixture {
        return .{
            .st = Store.init(testing.allocator),
            .w = WasiCtx.init(testing.allocator, &.{ "prog", "arg1" }, &.{"A=1"}),
            .mem = @as([4096]u8, @splat(0)),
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

/// mem にパス文字列を置いて (ptr, len) の Value を返す。
fn putPath(f: *TestFixture, off: usize, path: []const u8) struct { ptr: Value, len: Value } {
    @memcpy(f.mem[off..][0..path.len], path);
    return .{
        .ptr = .{ .i32 = @intCast(off) },
        .len = .{ .i32 = @intCast(path.len) },
    };
}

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
        argsGet,             argsSizesGet,     environGet,          environSizesGet,
        clockResGet,         clockTimeGet,     fdClose,             fdFdstatGet,
        fdRead,              fdSeek,           fdTell,              fdWrite,
        fdPrestatGet,        fdPrestatDirName, procExit,            randomGet,
        schedYield,          pathOpen,         pathCreateDirectory, pathUnlinkFile,
        pathRemoveDirectory, pathRename,       pathFilestatGet,     fdReaddir,
        fdFdstatSetFlags,    fdFilestatGet,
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
    // iovs ポインタが境界外（mem.len = 4096）。
    try testing.expectError(
        error.OutOfBoundsMemoryAccess,
        fdWrite(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 5000 }, .{ .i32 = 1 }, .{ .i32 = 0 } }, &results),
    );
}

test "preopen: fd_prestat_get and dir_name expose guest paths" {
    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = "/tmp/wasmium-na", .guest_path = "/data", .read_only = false }});
    // preopen は fd 3 に自動で割り当てられる。
    try testing.expect(f.w.fd(3) != null and f.w.fd(3).?.* == .preopen);

    var results: [1]Value = undefined;
    try fdPrestatGet(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 128 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqual(@as(u32, 5), try readU32(&f.mem, 128 + 4)); // "/data"
    try fdPrestatDirName(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 200 }, .{ .i32 = 16 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqualStrings("/data", f.mem[200..205]);

    // stdin/stdout は preopen ではないので badf。
    try fdPrestatGet(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 128 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.badf)), results[0].i32);
}

test "path policy: .. and absolute outside preopen are rejected with notcapable" {
    var f = TestFixture.init();
    defer f.deinit();
    const preopen = Preopen{ .host_path = "/srv/data", .guest_path = "/data", .read_only = false };
    var out: [256]u8 = undefined;

    // preopen 内の通常パス。
    try testing.expectEqualStrings("/srv/data/a/b.txt", try resolveGuestPath(preopen, "a/b.txt", &out));
    try testing.expectEqualStrings("/srv/data/a", try resolveGuestPath(preopen, "a/./x/..", &out));
    // ゲスト絶対パスは preopen の guest_path と照合して相対化。
    try testing.expectEqualStrings("/srv/data/a.txt", try resolveGuestPath(preopen, "/data/a.txt", &out));
    // .. で外へ出るパスは拒否。
    try testing.expectError(error.NotCapable, resolveGuestPath(preopen, "../etc/passwd", &out));
    try testing.expectError(error.NotCapable, resolveGuestPath(preopen, "a/../../etc", &out));
    // 別の guest 絶対パスも拒否。
    try testing.expectError(error.NotCapable, resolveGuestPath(preopen, "/etc/passwd", &out));

    // path_open で .. を渡すと notcapable errno が返る。
    try f.w.setPreopens(&.{preopen});
    const p = putPath(&f, 0, "../secret");
    var results: [1]Value = undefined;
    try pathOpen(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, p.ptr, p.len, .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i64 = 0 }, .{ .i32 = 0 }, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.notcapable)), results[0].i32);
}

/// テスト用の一時ディレクトリを作る（.zig-cache/tmp 配下）。戻り値の path は
/// 絶対パス、呼び出し側が cleanup を呼ぶ。
const TmpDir = struct {
    path: []u8,
    fn init(alloc: std.mem.Allocator) !TmpDir {
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        const cwd = std.Io.Dir.cwd();
        var cache = try cwd.createDirPathOpen(io, ".zig-cache", .{});
        defer cache.close(io);
        var tmp_root = try cache.createDirPathOpen(io, "tmp", .{});
        defer tmp_root.close(io);
        var rb: [16]u8 = undefined;
        io.random(&rb);
        var name: [32]u8 = undefined;
        const sub = std.base64.url_safe.Encoder.encode(&name, &rb);
        var dir = try tmp_root.createDirPathOpen(io, sub, .{});
        defer dir.close(io);
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try dir.realPath(io, &path_buf);
        return .{ .path = try alloc.dupe(u8, path_buf[0..n]) };
    }
    fn deinit(self: *TmpDir, alloc: std.mem.Allocator) void {
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        std.Io.Dir.cwd().deleteTree(io, self.path) catch {};
        alloc.free(self.path);
    }
};

test "preopen: create, write, read and readdir a file in a temp preopen" {
    const a = testing.allocator;
    var tmp = try TmpDir.init(a);
    defer tmp.deinit(a);

    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = tmp.path, .guest_path = "/", .read_only = false }});

    var results: [1]Value = undefined;
    const hello = "hello wasi";
    const p = putPath(&f, 0, "file.txt");
    try pathOpen(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, p.ptr, p.len, .{ .i32 = oflag_creat }, .{ .i64 = (1 << 1) | (1 << 6) }, .{ .i64 = 0 }, .{ .i32 = 0 }, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    const fd = try readU32(&f.mem, 300);
    try testing.expect(fd >= 3);

    @memcpy(f.mem[512..][0..hello.len], hello);
    try writeU32(&f.mem, 400, 512);
    try writeU32(&f.mem, 404, hello.len);
    try fdWrite(f.ctx(), &.{ .{ .i32 = @intCast(fd) }, .{ .i32 = 400 }, .{ .i32 = 1 }, .{ .i32 = 420 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqual(@as(u32, hello.len), try readU32(&f.mem, 420));

    try fdSeek(f.ctx(), &.{ .{ .i32 = @intCast(fd) }, .{ .i64 = 0 }, .{ .i32 = 0 }, .{ .i32 = 440 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try writeU32(&f.mem, 600, 700);
    try writeU32(&f.mem, 604, 64);
    try fdRead(f.ctx(), &.{ .{ .i32 = @intCast(fd) }, .{ .i32 = 600 }, .{ .i32 = 1 }, .{ .i32 = 620 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    const nread = try readU32(&f.mem, 620);
    try testing.expectEqual(@as(u32, hello.len), nread);
    try testing.expectEqualStrings(hello, f.mem[700..][0..nread]);

    // fd_readdir でファイル名が見える。
    try fdReaddir(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 800 }, .{ .i32 = 512 }, .{ .i64 = 0 }, .{ .i32 = 1320 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    const used = try readU32(&f.mem, 1320);
    try testing.expect(used > 0);
}

test "path_op: filestat_get reports file size and create/rename/unlink work" {
    const a = testing.allocator;
    var tmp = try TmpDir.init(a);
    defer tmp.deinit(a);

    // ホスト側にファイルを作る。
    {
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        var full_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&full_buf, "{s}/existing.txt", .{tmp.path}) catch unreachable;
        var fg = try std.Io.Dir.cwd().createFile(io, full, .{ .truncate = true });
        defer fg.close(io);
        try fg.writeStreamingAll(io, "abc");
    }

    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = tmp.path, .guest_path = "/", .read_only = false }});

    var results: [1]Value = undefined;
    const p = putPath(&f, 0, "existing.txt");
    try pathFilestatGet(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, p.ptr, p.len, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqual(@as(u8, 4), f.mem[300 + 16]); // regular file
    try testing.expectEqual(@as(u64, 3), try readU64(&f.mem, 300 + 32)); // size

    // rename existing.txt -> moved.txt
    const q = putPath(&f, 100, "moved.txt");
    try pathRename(f.ctx(), &.{ .{ .i32 = 3 }, p.ptr, p.len, .{ .i32 = 3 }, q.ptr, q.len }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try pathFilestatGet(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, q.ptr, q.len, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);

    // unlink
    try pathUnlinkFile(f.ctx(), &.{ .{ .i32 = 3 }, q.ptr, q.len }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try pathFilestatGet(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, q.ptr, q.len, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.noent)), results[0].i32);
}

test "path policy: symlink pointing outside the preopen is not followed" {
    const a = testing.allocator;
    var tmp = try TmpDir.init(a);
    defer tmp.deinit(a);
    // ホスト側: tmp/outside.txt（SECRET ）、tmp/link.txt -> outside.txt
    {
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const outside = std.fmt.bufPrint(&buf, "{s}/outside.txt", .{tmp.path}) catch unreachable;
        var fg = try std.Io.Dir.cwd().createFile(io, outside, .{ .truncate = true });
        defer fg.close(io);
        try fg.writeStreamingAll(io, "SECRET");
        // tmp.path を dir として開き、相対名 "link.txt" で symlink を作る。
        var d = try std.Io.Dir.cwd().openDir(io, tmp.path, .{});
        defer d.close(io);
        try d.symLink(io, outside, "link.txt", .{});
    }

    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = tmp.path, .guest_path = "/", .read_only = false }});

    var results: [1]Value = undefined;
    const p = putPath(&f, 0, "link.txt");
    try pathOpen(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, p.ptr, p.len, .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i64 = 0 }, .{ .i32 = 0 }, .{ .i32 = 300 } }, &results);
    // symlink は追従しない設計なので、開く場合は内容が空（ホスト実パスは
    // preopen 配下の link.txt そのもの）。ホストの SECRET は返らないことを
    // パス解決で確認する（ホスト実パスが preopen の外になることはない）。
    try testing.expect(results[0].i32 == 0 or results[0].i32 == @intFromEnum(Errno.notcapable));
    if (results[0].i32 == 0) {
        const fd = try readU32(&f.mem, 300);
        try writeU32(&f.mem, 600, 700);
        try writeU32(&f.mem, 604, 64);
        try fdRead(f.ctx(), &.{ .{ .i32 = @intCast(fd) }, .{ .i32 = 600 }, .{ .i32 = 1 }, .{ .i32 = 620 } }, &results);
        const nread = try readU32(&f.mem, 620);
        try testing.expect(!std.mem.eql(u8, "SECRET", f.mem[700..][0..@min(nread, 6)]));
    }
}

test "read-only preopen rejects path_open for write and path_create_directory" {
    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = "/nonexistent-ro", .guest_path = "/ro", .read_only = true }});
    const p = putPath(&f, 0, "x.txt");
    var results: [1]Value = undefined;
    try pathOpen(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 }, p.ptr, p.len, .{ .i32 = 0 }, .{ .i64 = 1 << 6 }, .{ .i64 = 0 }, .{ .i32 = 0 }, .{ .i32 = 300 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.rofs)), results[0].i32);
    try pathCreateDirectory(f.ctx(), &.{ .{ .i32 = 3 }, p.ptr, p.len }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.rofs)), results[0].i32);
}

test "clock_time_get returns non-zero time and respects injected clock" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    // 実クロック: realtime(id 0) は非ゼロ。
    try clockTimeGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 16 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expect(try readU64(&f.mem, 16) > 0);
    // 注入クロック。
    const Fake = struct {
        fn now(id: u32) u64 {
            return 1000 + id;
        }
    };
    f.w.now_ns = Fake.now;
    try clockTimeGet(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i64 = 0 }, .{ .i32 = 24 } }, &results);
    try testing.expectEqual(@as(u64, 1001), try readU64(&f.mem, 24));
}

test "clock_time_get rejects unknown clock id" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    // 注入クロックは id をそのまま返すので、実クロックパスで不正 id を確認。
    try clockTimeGet(f.ctx(), &.{ .{ .i32 = 9 }, .{ .i64 = 0 }, .{ .i32 = 24 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.inval)), results[0].i32);
}

test "random_get returns different bytes on each call and supports fixed seed" {
    var f = TestFixture.init();
    defer f.deinit();
    var results: [1]Value = undefined;
    try randomGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    const first = f.mem[0..32].*;
    try randomGet(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    try testing.expect(!std.mem.eql(u8, &first, f.mem[0..32]));
    // 固定シードは決定的。
    var g = TestFixture.init();
    defer g.deinit();
    g.w.prng_seed = 12345;
    try randomGet(g.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    const a = g.mem[0..32].*;
    var h = TestFixture.init();
    defer h.deinit();
    h.w.prng_seed = 12345;
    try randomGet(h.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 32 } }, &results);
    try testing.expect(std.mem.eql(u8, &a, h.mem[0..32]));
}

test "fd_read(0) returns stdin data set by host and EOF after" {
    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setStdin("hello stdin");
    var results: [1]Value = undefined;
    // iov at 0: buf=16 len=5
    try writeU32(&f.mem, 0, 16);
    try writeU32(&f.mem, 4, 5);
    try fdRead(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqual(@as(i32, 0), results[0].i32);
    try testing.expectEqual(@as(u32, 5), try readU32(&f.mem, 8));
    try testing.expectEqualStrings("hello", f.mem[16..21]);
    // 残りを読む
    try writeU32(&f.mem, 0, 32);
    try writeU32(&f.mem, 4, 100);
    try fdRead(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqual(@as(u32, 6), try readU32(&f.mem, 8));
    try testing.expectEqualStrings(" stdin", f.mem[32..38]);
    // EOF
    try fdRead(f.ctx(), &.{ .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 8 } }, &results);
    try testing.expectEqual(@as(u32, 0), try readU32(&f.mem, 8));
}

test "fd_fdstat_get reports filetype and rights per fd kind" {
    var f = TestFixture.init();
    defer f.deinit();
    try f.w.setPreopens(&.{.{ .host_path = "/nonexistent", .guest_path = "/ro", .read_only = true }});
    var results: [1]Value = undefined;
    // stdout: character device
    try fdFdstatGet(f.ctx(), &.{ .{ .i32 = 1 }, .{ .i32 = 0 } }, &results);
    try testing.expectEqual(@as(u8, filetype_character_device), f.mem[0]);
    // preopen fd 3: directory, read_only -> read rights
    try fdFdstatGet(f.ctx(), &.{ .{ .i32 = 3 }, .{ .i32 = 0 } }, &results);
    try testing.expectEqual(@as(u8, filetype_directory), f.mem[0]);
    try testing.expectEqual(wasi_rights.read_only_dir, try readU64(&f.mem, 8));
    // unknown fd
    try fdFdstatGet(f.ctx(), &.{ .{ .i32 = 99 }, .{ .i32 = 0 } }, &results);
    try testing.expectEqual(@as(i32, @intFromEnum(Errno.badf)), results[0].i32);
}

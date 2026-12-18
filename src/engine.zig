//! モジュール読み込み・インポート解決・実行を束ねる Engine 層。
//!
//! 現時点では WASI preview1 インポートの解決と単一（または複数）モジュールの
//! 実行に対応する。将来はインポート＝他インスタンスのエクスポート（リンク）や
//! 権限ラップ（permissions_hash）をここに追加する。
//!
//! メモリ所有の分担:
//! - `store`: 関数・メモリ・グローバル・テーブルの本体を所有する。
//! - `loaded[].arena`: 各モジュールのデコード結果（Module の各スライス）を所有する。
//! - `loaded[].instance`: index→address マッピング配列を `alloc` から確保し、deinit で解放する。

const std = @import("std");
const store = @import("store.zig");
const module = @import("module.zig");
const decoder = @import("decoder.zig");
const instance = @import("instance.zig");
const interp = @import("interp.zig");
const wasi = @import("wasi.zig");
const value = @import("value.zig");
const snap = @import("snapshot.zig");

const Store = store.Store;
const Module = module.Module;
const Instance = instance.Instance;
const Interpreter = interp.Interpreter;
const Value = value.Value;
const Extern = instance.Extern;

/// WASI preview1 の単一フラットモジュール名。
pub const wasi_module_name = "wasi_snapshot_preview1";

pub const Error = error{
    /// インポートのモジュール名が解決できない（現状 WASI 以外）。
    UnknownImportModule,
    /// WASI インポート名が `wasi.Fn` に存在しない。
    UnknownWasiImport,
    /// WASI インポートが関数でない（WASI インポートは全て関数のはず）。
    WasiImportNotFunc,
    /// WASI インポートの宣言型が host 実装と両立しない。
    WasiImportTypeMismatch,
    /// インポートの型インデックスが範囲外。
    InvalidTypeIndex,
    /// エントリポイント（`_start` または start セクション）が無い。
    NoEntryPoint,
    /// 名前付きエクスポートが見つからない。
    UnknownExport,
} || interp.Error || instance.Error || decoder.Error;

/// 読み込み済みのモジュール 1 つ分。
const Loaded = snap.Loaded;

pub const Engine = struct {
    alloc: std.mem.Allocator,
    store: Store,
    /// WASI コンテキスト。`hostFuncs` の userdata が指すため、Engine の
    /// 移動でアドレスが変わらないようヒープに置く。
    wasi_ctx: *wasi.WasiCtx,
    host_funcs: [std.meta.fields(wasi.Fn).len]interp.HostFunc,
    loaded: std.ArrayList(Loaded),
    /// `resumeFrom` で復元した args/environ を所有するアリーナ。
    /// `init` 経由の場合は空（args/environ は借用のまま）。
    resume_arena: std.heap.ArenaAllocator,

    pub fn init(alloc: std.mem.Allocator, args: []const []const u8, environ: []const []const u8) std.mem.Allocator.Error!Engine {
        const ctx = try alloc.create(wasi.WasiCtx);
        errdefer alloc.destroy(ctx);
        ctx.* = wasi.WasiCtx.init(alloc, args, environ);
        return .{
            .alloc = alloc,
            .store = Store.init(alloc),
            .wasi_ctx = ctx,
            .host_funcs = wasi.hostFuncs(ctx),
            .loaded = .empty,
            .resume_arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *Engine) void {
        for (self.loaded.items) |*l| {
            l.instance.deinit(self.alloc);
            l.arena.deinit();
        }
        self.loaded.deinit(self.alloc);
        self.store.deinit();
        self.wasi_ctx.deinit();
        self.alloc.destroy(self.wasi_ctx);
        self.resume_arena.deinit();
    }

    /// 現在の実行時状態（Store + loaded + WasiCtx）を snapshot バイト列へ
    /// 直列化する。返り値は呼び出し側が `alloc.free` で解放する。
    pub fn snapshot(self: *const Engine, alloc: std.mem.Allocator) snap.SerializeError![]u8 {
        return snap.serializeEngine(alloc, &self.store, self.loaded.items, self.wasi_ctx);
    }

    /// snapshot バイト列から新しい Engine を復元する。`run` / `invoke` を
    /// そのまま続行できる（グローバル・メモリ・stdout/stderr・exit_code・
    /// args/environ が保存される）。
    pub fn resumeFrom(alloc: std.mem.Allocator, bytes: []const u8) snap.DeserializeError!Engine {
        var data = try snap.deserializeEngine(alloc, bytes);
        errdefer data.deinit();

        const ctx = try alloc.create(wasi.WasiCtx);
        errdefer alloc.destroy(ctx);
        ctx.* = .{
            .alloc = alloc,
            .args = data.args,
            .environ = data.environ,
            .stdout = .{ .items = data.stdout, .capacity = data.stdout.len },
            .stderr = .{ .items = data.stderr, .capacity = data.stderr.len },
            .exit_code = data.exit_code,
            .prng = .{ .s = data.prng_s },
        };

        return .{
            .alloc = alloc,
            .store = data.store,
            .wasi_ctx = ctx,
            .host_funcs = wasi.hostFuncs(ctx),
            .loaded = data.loaded,
            .resume_arena = data.resume_arena,
        };
    }

    /// モジュールをデコードし、WASI インポートを解決してインスタンス化する。
    /// 返す値はこの Engine 内でのモジュールインデックス。
    ///
    /// `bytes` は参照を保持しない（デコード時に arena へコピーする）。
    pub fn load(self: *Engine, bytes: []const u8) Error!u32 {
        const module_idx: u32 = @intCast(self.loaded.items.len);

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();

        var d = decoder.Decoder.init(arena.allocator(), bytes);
        const m = try d.decode();

        // resolveImports が host 関数を Store へ追加するため、その失敗も
        // 含めて巻き戻せるよう事前長をここで控える。
        const pre_funcs = self.store.funcs.items.len;
        const pre_mems = self.store.mems.items.len;
        const pre_globals = self.store.globals.items.len;
        const pre_tables = self.store.tables.items.len;
        const pre_datas = self.store.datas.items.len;
        const pre_elems = self.store.elems.items.len;
        const pre_structs = self.store.structs.items.len;
        const pre_arrays = self.store.arrays.items.len;
        const pre_tags = self.store.tags.items.len;
        const pre_exns = self.store.exns.items.len;
        const pre_extern_boxes = self.store.extern_boxes.items.len;

        const imports = self.resolveImports(&m) catch |err| {
            self.store.rollbackTo(pre_funcs, pre_mems, pre_globals, pre_tables, pre_datas, pre_elems, pre_structs, pre_arrays, pre_tags, pre_exns, pre_extern_boxes);
            return err;
        };
        defer self.alloc.free(imports);

        const inst = instance.instantiate(self.alloc, &self.store, module_idx, &m, imports) catch |err| {
            self.store.rollbackTo(pre_funcs, pre_mems, pre_globals, pre_tables, pre_datas, pre_elems, pre_structs, pre_arrays, pre_tags, pre_exns, pre_extern_boxes);
            return err;
        };
        var inst_mut = inst;
        errdefer {
            inst_mut.deinit(self.alloc);
            self.store.rollbackTo(pre_funcs, pre_mems, pre_globals, pre_tables, pre_datas, pre_elems, pre_structs, pre_arrays, pre_tags, pre_exns, pre_extern_boxes);
        }

        try self.loaded.append(self.alloc, .{ .arena = arena, .module = m, .instance = inst });
        return module_idx;
    }

    /// モジュールのインポート（順序通り）を「解決済み外部値」へ変換する。
    /// 現状は WASI preview1 の関数インポートのみ対応。
    fn resolveImports(self: *Engine, m: *const Module) Error![]const Extern {
        const imports = try self.alloc.alloc(Extern, m.imports.len);
        errdefer self.alloc.free(imports);
        for (m.imports, 0..) |imp, i| {
            imports[i] = try self.resolveImport(m, imp);
        }
        return imports;
    }

    fn resolveImport(self: *Engine, m: *const Module, imp: module.Import) Error!Extern {
        if (!std.mem.eql(u8, imp.module, wasi_module_name)) return error.UnknownImportModule;
        const fn_enum = std.meta.stringToEnum(wasi.Fn, imp.name) orelse return error.UnknownWasiImport;
        const host_idx: u32 = @intFromEnum(fn_enum);
        const type_idx: u32 = switch (imp.desc) {
            .func => |t| t,
            else => return error.WasiImportNotFunc,
        };
        const func_type = m.funcType(type_idx) orelse return error.InvalidTypeIndex;
        if (!wasi.hostDeclaredTypeCompatible(fn_enum, func_type)) return error.WasiImportTypeMismatch;

        // FuncInst の型は「インポートの宣言型」を使う。call 命令の引数ポップ数は
        // この型に従うため、モジュール側の期待と一致させる必要がある。
        // 注: zig の wasm32-wasi が生成する fd_fdstat_get は仕様より引数が 1 つ
        // 多い（LLVM レガシー ABI）。ホスト実装側は先頭の引数だけを読むので、
        // 宣言型をそのまま使えば余分な引数は無害にポップされる。
        const addr = try self.store.allocateFunc(.{
            .type = func_type,
            .code = .{ .host = host_idx },
        });
        return .{ .func = addr };
    }

    /// 名前付きエクスポート関数を実行する。戻り値は `self.alloc` が所有する
    /// スライスで、呼び出し側が `self.alloc.free` で解放する。
    pub fn invoke(self: *Engine, module_idx: u32, export_name: []const u8, args: []const Value) Error![]Value {
        const inst = &self.loaded.items[module_idx].instance;
        for (inst.exports) |e| {
            if (!std.mem.eql(u8, e.name, export_name)) continue;
            return switch (e.value) {
                .func => |a| self.invokeFunc(a, args),
                else => error.InvalidFuncIndex,
            };
        }
        return error.UnknownExport;
    }

    /// 関数アドレスを直接実行する（`_start` / start セクション用）。
    /// 戻り値は `self.alloc` が所有するスライスで、呼び出し側が
    /// `self.alloc.free` で解放する。
    pub fn invokeFunc(self: *Engine, addr: store.FuncAddr, args: []const Value) Error![]Value {
        const modules = try self.alloc.alloc(*const Module, self.loaded.items.len);
        defer self.alloc.free(modules);
        for (self.loaded.items, 0..) |*l, i| modules[i] = &l.module;

        const instances = try self.alloc.alloc(*const Instance, self.loaded.items.len);
        defer self.alloc.free(instances);
        for (self.loaded.items, 0..) |*l, i| instances[i] = &l.instance;

        var interpreter = Interpreter.init(self.alloc, &self.store, modules, instances, &self.host_funcs);
        defer interpreter.deinit();
        const results = try interpreter.invoke(addr, args);
        // インタプリタのスタックは defer で解放されるため、結果を所有する
        // スライスへコピーして返す（そうしないとダングリングになる）。
        return try self.alloc.dupe(Value, results);
    }

    /// エントリポイント（`_start` エクスポート、無ければ start セクション）を実行する。
    /// `proc_exit` による終了（`error.ProcExit`）は正常終了として扱い、
    /// 終了コードは `self.exitCode()` で読む。
    pub fn run(self: *Engine, module_idx: u32) Error!void {
        const inst = &self.loaded.items[module_idx].instance;
        var start_addr: ?store.FuncAddr = null;
        for (inst.exports) |e| {
            if (std.mem.eql(u8, e.name, "_start")) {
                start_addr = switch (e.value) {
                    .func => |a| a,
                    else => null,
                };
                break;
            }
        }
        const addr = start_addr orelse inst.start orelse return error.NoEntryPoint;
        const result = self.invokeFunc(addr, &.{}) catch |err| switch (err) {
            error.ProcExit => return,
            else => return err,
        };
        defer self.alloc.free(result);
        // _start が proc_exit を呼ばずに正常 return した場合は終了コード 0。
        // wasi-libc は main が 0 を返すと _start がそのまま return する（exit.c）。
        self.wasi_ctx.exit_code = 0;
    }

    /// 標準出力バッファ（ホスト関数 fd_write が書き込む）。
    pub fn stdout(self: *Engine) []const u8 {
        return self.wasi_ctx.stdout.items;
    }

    /// 標準エラーバッファ。
    pub fn stderr(self: *Engine) []const u8 {
        return self.wasi_ctx.stderr.items;
    }

    /// `proc_exit` が設定した終了コード。無ければ null。
    pub fn exitCode(self: *Engine) ?u32 {
        return self.wasi_ctx.exit_code;
    }
};

// ---- テスト ----

const testing = std.testing;

/// テスト用バイトビルダー。uleb128 と文字列の追記を手軽にする。
const Builder = struct {
    list: std.ArrayList(u8) = .empty,
    a: std.mem.Allocator,

    fn uleb(self: *Builder, x: u64) !void {
        var v = x;
        while (true) {
            var b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            try self.list.append(self.a, b);
            if (v == 0) break;
        }
    }

    fn byte(self: *Builder, b: u8) !void {
        try self.list.append(self.a, b);
    }

    fn str(self: *Builder, s: []const u8) !void {
        try self.uleb(s.len);
        try self.list.appendSlice(self.a, s);
    }
};

/// 「hello world」を fd_write(1, …) で出力する最小 wasm モジュールを組み立てる。
/// `exit_via_proc_exit` が true なら proc_exit(0) で終了し、false なら _start が
/// そのまま return する（wasi-libc が main==0 で取る経路）。
fn buildHelloWasm(a: std.mem.Allocator, exit_via_proc_exit: bool) ![]u8 {
    var b = Builder{ .a = a };
    // マジック + バージョン
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // 型セクション: type0=(i32,i32,i32,i32)->i32 (fd_write), type1=(i32)->() (proc_exit),
    // type2=()->() (_start)
    {
        var s = Builder{ .a = a };
        try s.uleb(3);
        try s.byte(0x60);
        try s.uleb(4);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.byte(0x60);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.uleb(0);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(0);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // インポート: fd_write (type0), proc_exit (type1)
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.str(wasi_module_name);
        try s.str("fd_write");
        try s.byte(0x00); // func
        try s.uleb(0); // type 0
        try s.str(wasi_module_name);
        try s.str("proc_exit");
        try s.byte(0x00); // func
        try s.uleb(1); // type 1
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // 関数セクション: 1 個（_start、type2 = ()->()）
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(2); // type 2 = ()->()
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // メモリセクション: min 1 ページ
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x00); // limits flag 0 (min only)
        try s.uleb(1); // min = 1
        try b.byte(5);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // エクスポート: "memory" (mem 0), "_start" (func 2)
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.str("memory");
        try s.byte(0x02); // mem
        try s.uleb(0);
        try s.str("_start");
        try s.byte(0x00); // func
        try s.uleb(2); // import 0,1 + defined 0 => funcidx 2
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // コードセクション: _start 本体
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        // ボディ: ローカル 0 個 + 命令列
        var body = Builder{ .a = a };
        try body.uleb(0); // ローカル宣言 0 個
        // iovs[0].buf = 0 (オフセット 16)
        try body.byte(0x41);
        try body.uleb(16); // i32.const 16
        try body.byte(0x41);
        try body.uleb(0); // i32.const 0
        try body.byte(0x36);
        try body.uleb(0); // align
        try body.uleb(0); // offset
        // iovs[0].len = 12 (オフセット 20)
        try body.byte(0x41);
        try body.uleb(20); // i32.const 20
        try body.byte(0x41);
        try body.uleb(12); // i32.const 12
        try body.byte(0x36);
        try body.uleb(0);
        try body.uleb(0);
        // fd_write(1, iovs=16, iovs_len=1, nwritten=24)
        try body.byte(0x41);
        try body.uleb(1); // fd
        try body.byte(0x41);
        try body.uleb(16); // iovs
        try body.byte(0x41);
        try body.uleb(1); // iovs_len
        try body.byte(0x41);
        try body.uleb(24); // nwritten
        try body.byte(0x10);
        try body.uleb(0); // call 0 = fd_write
        try body.byte(0x1a); // drop
        if (exit_via_proc_exit) {
            // proc_exit(0)
            try body.byte(0x41);
            try body.uleb(0);
            try body.byte(0x10);
            try body.uleb(1); // call 1 = proc_exit
        }
        try body.byte(0x0b); // end
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // データセクション: "hello world\n" をオフセット 0 に配置
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x00); // アクティブ・memory 0
        try s.byte(0x41);
        try s.uleb(0); // i32.const 0
        try s.byte(0x0b); // end
        try s.uleb(12);
        try s.list.appendSlice(a, "hello world\n");
        try b.byte(11);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    return b.list.toOwnedSlice(a);
}

test "engine runs wasi hello world" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, true);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    const module_idx = try engine.load(wasm);
    try engine.run(module_idx);

    try testing.expectEqualStrings("hello world\n", engine.stdout());
    try testing.expectEqual(@as(?u32, 0), engine.exitCode());
}

test "engine run sets exit 0 when _start returns normally" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, false);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    const module_idx = try engine.load(wasm);
    try engine.run(module_idx);

    try testing.expectEqualStrings("hello world\n", engine.stdout());
    // proc_exit を呼ばずに _start が return したので、run が終了コードを 0 に設定する。
    try testing.expectEqual(@as(?u32, 0), engine.exitCode());
}

test "engine invoke returns owned result" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, false);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    const module_idx = try engine.load(wasm);
    const result = try engine.invoke(module_idx, "_start", &.{});
    defer engine.alloc.free(result);
    try testing.expectEqual(@as(usize, 0), result.len);
    try testing.expectEqualStrings("hello world\n", engine.stdout());
}

test "engine invoke unknown export" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, false);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    const module_idx = try engine.load(wasm);
    try testing.expectError(error.UnknownExport, engine.invoke(module_idx, "nope", &.{}));
}

test "engine load resolves wasi imports" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, true);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    const module_idx = try engine.load(wasm);
    try testing.expectEqual(@as(u32, 0), module_idx);
    try testing.expectEqual(@as(usize, 1), engine.loaded.items.len);
    // 関数は 2 インポート (fd_write, proc_exit) + 1 定義 (_start) で計 3。
    try testing.expectEqual(@as(usize, 3), engine.loaded.items[0].instance.funcs.len);
}

test "engine load rolls back GC heap when instantiation fails" {
    const a = testing.allocator;
    // type 0: struct {}; type 1: () -> (); global 0: (ref null 0) = struct.new_default 0;
    // memory min 0; active data segment at offset 0 with 4 bytes → DataOutOfBounds。
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x02, 0x5F, 0x00, 0x60, 0x00, 0x00, // types
        0x05, 0x03, 0x01, 0x00, 0x00, // memory min 0
        0x06, 0x08, 0x01, 0x63, 0x00, 0x00, 0xFB, 0x01, 0x00, 0x0B, // global
        0x0B, 0x0A, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x04, 0x01, 0x02, 0x03, 0x04, // data
    };
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    try testing.expectError(error.DataOutOfBounds, engine.load(&wasm));
    try testing.expectEqual(@as(usize, 0), engine.store.structs.items.len);
    try testing.expectEqual(@as(usize, 0), engine.store.arrays.items.len);
    try testing.expectEqual(@as(usize, 0), engine.store.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), engine.loaded.items.len);
}

test "engine rejects unknown wasi import" {
    const a = testing.allocator;
    // インポート "wasi_snapshot_preview1"."not_a_real_fn" のみを持つモジュール。
    const wasm = try buildUnknownImportWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    try testing.expectError(error.UnknownWasiImport, engine.load(wasm));
}

test "engine rejects wasi import with mismatched signature" {
    const a = testing.allocator;
    const wasm = try buildWrongWasiImportWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    try testing.expectError(error.WasiImportTypeMismatch, engine.load(wasm));
    // 失敗したインポート解決の host 関数割り当ては巻き戻る。
    try testing.expectEqual(@as(usize, 0), engine.store.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), engine.loaded.items.len);
}

fn buildWrongWasiImportWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // 型: ()->()
    var s = Builder{ .a = a };
    try s.uleb(1);
    try s.byte(0x60);
    try s.uleb(0);
    try s.uleb(0);
    try b.byte(1);
    try b.uleb(s.list.items.len);
    try b.list.appendSlice(a, s.list.items);
    s.list.deinit(a);
    // インポート: args_get だが署名は ()->()
    var im = Builder{ .a = a };
    try im.uleb(1);
    try im.str(wasi_module_name);
    try im.str("args_get");
    try im.byte(0x00);
    try im.uleb(0);
    try b.byte(2);
    try b.uleb(im.list.items.len);
    try b.list.appendSlice(a, im.list.items);
    im.list.deinit(a);
    return b.list.toOwnedSlice(a);
}

fn buildUnknownImportWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // 型: (i32)->()
    var s = Builder{ .a = a };
    try s.uleb(1);
    try s.byte(0x60);
    try s.uleb(1);
    try s.byte(0x7f);
    try s.uleb(0);
    try b.byte(1);
    try b.uleb(s.list.items.len);
    try b.list.appendSlice(a, s.list.items);
    s.list.deinit(a);
    // インポート: 不明な名前
    var im = Builder{ .a = a };
    try im.uleb(1);
    try im.str(wasi_module_name);
    try im.str("not_a_real_fn");
    try im.byte(0x00);
    try im.uleb(0);
    try b.byte(2);
    try b.uleb(im.list.items.len);
    try b.list.appendSlice(a, im.list.items);
    im.list.deinit(a);
    return b.list.toOwnedSlice(a);
}

test "engine rejects non-wasi import module" {
    const a = testing.allocator;
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    var s = Builder{ .a = a };
    try s.uleb(1);
    try s.byte(0x60);
    try s.uleb(0);
    try s.uleb(0);
    try b.byte(1);
    try b.uleb(s.list.items.len);
    try b.list.appendSlice(a, s.list.items);
    s.list.deinit(a);
    var im = Builder{ .a = a };
    try im.uleb(1);
    try im.str("env");
    try im.str("foo");
    try im.byte(0x00);
    try im.uleb(0);
    try b.byte(2);
    try b.uleb(im.list.items.len);
    try b.list.appendSlice(a, im.list.items);
    im.list.deinit(a);
    const wasm = try b.list.toOwnedSlice(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();

    try testing.expectError(error.UnknownImportModule, engine.load(wasm));
}

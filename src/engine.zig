//! モジュール読み込み・インポート解決・実行を束ねる Engine 層。
//!
//! インポート解決は関数インポートのみ対応する:
//! - WASI preview1（`wasi_snapshot_preview1`）は常に登録済み。
//! - それ以外のモジュール名は `registerHostModule()` で登録したカスタム
//!   ホストモジュールから名前（モジュール名 + 関数名）で解決する。未登録の
//!   モジュール/関数はロード時にエラーになるため、「どのインポートが満た
//!   せるか」がそのままケーパビリティになる。
//! 将来はインポート＝他インスタンスのエクスポート（リンク）や
//! 権限ラップ（permissions_hash）をここに追加する。
//!
//! ホスト関数レジストリ:
//! - WASI の 17 関数が添字 0..16（`wasi.Fn` の宣言順）を占める。
//! - カスタムホスト関数は登録順に 17 以降へ並び、`Code.host` はこの添字。
//!   snapshot にはネイティブ実装を含めず添字のみを保存する。復元は
//!   `resumeFrom()` →（カスタム分があれば同じ順序で）`registerHostModule()`
//!   の順に行い、実行時に関数ポインタと userdata が再バインドされる。
//!
//! ホスト→wasm のイベントと再入（issue 0004）:
//! wasmium は非再入モデルを取る。
//! - 1 回の `invoke` / `run` の実行中（ホスト関数の中を含む）に、同じ
//!   Engine をもう一度 `invoke` / `invokeFunc` すると `error.ReentrantInvoke`
//!   を返す（外側のスタックと共有 Store を壊さないため）。
//! - ホスト関数からイベントを配送したい場合は `queueEvent()` で積み、
//!   invoke が返った後に `drainEvents()` で順次 wasm のエクスポートを呼ぶ。
//! - wasm 側は「ホスト関数を呼んで待つ」同期モデルと、「`poll_event()` 等で
//!   キューから取り出す」協調モデルのどちらでも書ける。ホスト関数の
//!   エラーは trap（`Error` を返す）か、戻り値でステータスを返す設計を
//!   選べる（zatta は後者）。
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
const validator = @import("validator.zig");

const Store = store.Store;
const Module = module.Module;
const Instance = instance.Instance;
const Interpreter = interp.Interpreter;
const Value = value.Value;
const Extern = instance.Extern;

/// WASI preview1 の単一フラットモジュール名。
pub const wasi_module_name = "wasi_snapshot_preview1";

/// ホスト関数レジストリ全体（WASI + カスタム）の最大長。`store.Code.host` は
/// u32 だが、snapshot では `Code` を 1 バイトタグ + ペイロードで書くため、
/// `FuncInst.code` が 1 バイトに収まる範囲（255 以下）に制限する。
pub const max_host_funcs: usize = 255;

pub const Error = error{
    /// インポートのモジュール名が WASI にも登録済みホストモジュールにも無い。
    UnknownImportModule,
    /// WASI インポート名が `wasi.Fn` に存在しない。
    UnknownWasiImport,
    /// 登録済みホストモジュールにインポート名が無い。
    UnknownHostImport,
    /// WASI インポートが関数でない（WASI インポートは全て関数のはず）。
    WasiImportNotFunc,
    /// カスタムホストモジュールのインポートが関数でない（非関数値は未対応）。
    HostImportNotFunc,
    /// WASI インポートの宣言型が host 実装と両立しない。
    WasiImportTypeMismatch,
    /// カスタムホストインポートの宣言型が登録済み関数型と両立しない。
    HostImportTypeMismatch,
    /// インポートの型インデックスが範囲外。
    InvalidTypeIndex,
    /// `registerHostModule` / `addHostFunc` の引数が不正（空のモジュール名・
    /// 関数名、WASI モジュール名の再登録、同名モジュール/関数の重複、
    /// WASI の関数名の再利用）。
    InvalidHostModule,
    /// 登録するホスト関数がレジストリ上限（`max_host_funcs`）を超える。
    TooManyHostFuncs,
    /// エントリポイント（`_start` または start セクション）が無い。
    NoEntryPoint,
    /// 名前付きエクスポートが見つからない。
    UnknownExport,
    /// モジュール検証（issue 0006）に失敗した（詳細は validator.Error）。
    ValidationFailed,
    /// issue 0008: resume 時に `Code.host` の型が登録済み FuncType と両立しない。
    InvalidHostImport,
} || interp.Error || instance.Error || decoder.Error || snap.DeserializeError;

/// `registerHostModule` / `addHostFunc` に渡すホスト関数 1 つ分の定義。
pub const HostFunc = struct {
    /// モジュール内の関数名（`(import "<module>" "<name>")` の `<name>`）。
    /// `registerHostModule` / `addHostFunc` がコピーして所有する。
    name: []const u8,
    type: module.FuncType,
    /// 呼び出し時に `HostCtx.userdata` として渡される値。
    userdata: ?*anyopaque = null,
    /// 実装。args は `type.params` と同数、results は `type.results` と同数の
    /// 出力バッファ。
    func: *const fn (ctx: interp.HostCtx, args: []const Value, results: []Value) interp.Error!void,
};

/// 登録済みのカスタムホストモジュール 1 つ分。
const HostModule = struct {
    /// モジュール名（WASM の `(import "name" ...)` の "name"）。呼び出し側から
    /// 借用する（`registerHostModule` はコピーしない）。
    name: []const u8,
    /// このモジュールに属するホスト関数のレジストリ上の開始添字。
    func_start: usize,
    /// モジュール内の関数名（`func_names[i]` はレジストリ添字
    /// `func_start + i` に対応）。`registerHostModule` がコピーして所有する。
    func_names: [][]const u8,
};

/// 読み込み済みのモジュール 1 つ分。
const Loaded = snap.Loaded;

/// ホスト関数の実装型 `host_type` に対して、モジュールが宣言したインポート
/// 型 `declared` が安全に呼び出せるか。`wasi.hostDeclaredTypeCompatible` と
/// 同じ規則（結果型は完全一致、引数型は host 署名の接頭辞と一致し、余分な
/// 引数は無視してよい）を任意のホスト関数に適用する。
pub fn hostDeclaredTypeCompatible(host_type: module.FuncType, declared: module.FuncType) bool {
    if (declared.results.len != host_type.results.len) return false;
    if (declared.params.len < host_type.params.len) return false;
    for (host_type.params, 0..) |sp, i| {
        if (!declared.params[i].eql(sp)) return false;
    }
    for (host_type.results, 0..) |sr, i| {
        if (!declared.results[i].eql(sr)) return false;
    }
    return true;
}

/// 所有権を移譲したバイト列から `ArrayList(u8)` を組み立てる（再確保せずに
/// そのまま items として使う）。0.17 の `pointer_stability` フィールド等、
/// バージョン差のある内部フィールドを触らずに済ませるため init を使う。
fn listFromOwnedBytes(alloc: std.mem.Allocator, bytes: []u8) std.ArrayList(u8) {
    var list: std.ArrayList(u8) = .empty;
    list.items = bytes;
    list.capacity = bytes.len;
    // 0.17 では `pointer_stability: std.debug.SafetyLock` を持ち、`.{}` で
    // 既定値（runtime safety なしなら unknown）になる。0.16 には無いフィールド。
    if (@typeInfo(@TypeOf(list)) == .@"struct" and @hasField(@TypeOf(list), "pointer_stability")) {
        @field(list, "pointer_stability") = .{};
    }
    _ = alloc;
    return list;
}

/// 実行リソース制限（issue 0002）。`interp.RunLimits` の再エクスポート。
pub const RunLimits = interp.RunLimits;

/// `Engine.resumeFromWith` 用のオプション（issue 0008）。
pub const ResumeOptions = struct {
    /// 再登録するカスタムホストモジュール（snapshot 時の registerHostModule と
    /// 同じ順序）。Code.host の添字は「WASI 分 + 登録順」で安定している。
    host_modules: []const HostModuleSpec = &.{},
};

/// resume 時に再登録するホストモジュール 1 つ分の指定。
pub const HostModuleSpec = struct {
    name: []const u8,
    funcs: []const HostFunc,
};

/// `Engine.loadWithOptions` 用の読み込みオプション（issue 0006）。
pub const LoadOptions = struct {
    /// デコード後にモジュール検証（`validator.validateModule`）を行うか。
    /// 既定は true（信頼できない wasm を想定）。不正な wasm をあえて
    /// 読み込むテスト等では false にする。
    validate: bool = true,
};

/// ホストが wasm へ配送するイベント 1 件（issue 0004）。
/// 順次 invoke モデルのための単純なキュー要素。
pub const QueuedEvent = struct {
    module_idx: u32,
    export_name: []const u8,
    args: []Value,
};

pub const Engine = struct {
    alloc: std.mem.Allocator,
    store: Store,
    /// WASI コンテキスト。`hostFuncs` の userdata が指すため、Engine の
    /// 移動でアドレスが変わらないようヒープに置く。
    wasi_ctx: *wasi.WasiCtx,
    /// ホスト関数レジストリ。先頭に WASI の 17 関数（`wasi.Fn` の宣言順）、
    /// 続けて `registerHostModule` で登録した関数が登録順に並ぶ。
    /// `store.Code.host` はこの配列の添字。Engine の移動で関数の userdata
    /// が指す先（wasi_ctx 等）のアドレスが変わらないよう、本体はヒープに置く。
    host_funcs: std.ArrayList(interp.HostFunc),
    /// 登録済みのカスタムホストモジュール（登録順）。
    host_modules: std.ArrayList(HostModule),
    /// 実行リソース制限（issue 0002）。`setLimits` で設定する。既定はすべて
    /// null（無制限）。`max_memory_bytes` は `store.memory_cap` と同期する。
    limits: RunLimits = .{},
    /// 非再入ガード（issue 0004）。invoke/run の実行中に、ホスト関数の中から
    /// 同じ Engine を再入して invoke すると `error.ReentrantInvoke` を返す。
    in_invoke: bool = false,
    /// イベントキュー（issue 0004）。ホスト関数は実行中に
    /// `queueEvent()` でイベントを積み、invoke が返った後に
    /// `drainEvents()` で順次 wasm のエクスポートを呼ぶ。
    events: std.ArrayList(QueuedEvent) = .empty,
    loaded: std.ArrayList(Loaded),
    /// `resumeFrom` で復元した args/environ を所有するアリーナ。
    /// `init` 経由の場合は空（args/environ は借用のまま）。
    resume_arena: std.heap.ArenaAllocator,
    /// issue 0008: snapshot のヘッダに埋め込まれたホスト extra（Engine 所有）。
    extra_bytes: []u8 = &.{},

    pub fn init(alloc: std.mem.Allocator, args: []const []const u8, environ: []const []const u8) std.mem.Allocator.Error!Engine {
        const ctx = try alloc.create(wasi.WasiCtx);
        errdefer alloc.destroy(ctx);
        ctx.* = wasi.WasiCtx.init(alloc, args, environ);

        var funcs: std.ArrayList(interp.HostFunc) = .empty;
        const wasi_funcs = wasi.hostFuncs(ctx);
        try funcs.ensureTotalCapacity(alloc, max_host_funcs);
        funcs.appendSliceAssumeCapacity(&wasi_funcs);

        return .{
            .alloc = alloc,
            .store = Store.init(alloc),
            .wasi_ctx = ctx,
            .host_funcs = funcs,
            .host_modules = .empty,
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
        for (self.host_modules.items) |hm| {
            for (hm.func_names) |n| self.alloc.free(n);
            self.alloc.free(hm.func_names);
        }
        self.host_modules.deinit(self.alloc);
        self.host_funcs.deinit(self.alloc);
        for (self.events.items) |ev| {
            self.alloc.free(ev.export_name);
            self.alloc.free(ev.args);
        }
        self.events.deinit(self.alloc);
        self.store.deinit();
        self.wasi_ctx.deinit();
        self.alloc.destroy(self.wasi_ctx);
        self.resume_arena.deinit();
        if (self.extra_bytes.len != 0) self.alloc.free(self.extra_bytes);
    }

    /// カスタムホストモジュールを登録し、その wasm の `(import "<name>" "<fn>")`
    /// を解決できるようにする。`funcs[i].func` が呼ばれるときの `userdata` は
    /// `funcs[i].userdata` がそのまま渡される。
    ///
    /// - `name` は呼び出し側が所有する（Engine の生存期間中有効であること）。
    ///   関数名はコピーする。
    /// - 同じモジュール名の再登録、WASI モジュール名、同一モジュール内の
    ///   関数名重複、WASI の関数名の再利用は `error.InvalidHostModule`。
    /// - レジストリが `max_host_funcs` を超える場合は
    ///   `error.TooManyHostFuncs`。
    /// - 既にロードしたモジュールには影響しない（ロード時の解決済み添字が
    ///   レジストリの並びに依存する）。
    pub fn registerHostModule(self: *Engine, name: []const u8, funcs: []const HostFunc) Error!void {
        const defs = try self.alloc.alloc(HostFunc, funcs.len);
        defer self.alloc.free(defs);
        @memcpy(defs, funcs);
        return self.registerHostFuncs(name, defs);
    }

    /// 単一のホスト関数をモジュールへ追加する。モジュールが未登録なら
    /// 新規に登録する。同じモジュール名への複数回の呼び出しは登録順に
    /// 関数を追加していく。`registerHostModule` の後に続けて呼ぶことは
    /// できない（モジュール単位の登録になっている。再登録は
    /// `InvalidHostModule`）。
    pub fn addHostFunc(self: *Engine, module_name: []const u8, func: HostFunc) Error!void {
        if (module_name.len == 0 or func.name.len == 0) return error.InvalidHostModule;
        if (std.mem.eql(u8, module_name, wasi_module_name)) return error.InvalidHostModule;
        if (std.meta.stringToEnum(wasi.Fn, func.name) != null) return error.InvalidHostModule;
        const existing = self.findHostModule(module_name);
        if (existing) |hm| {
            for (hm.func_names) |n| {
                if (std.mem.eql(u8, n, func.name)) return error.InvalidHostModule;
            }
        }
        if (self.host_funcs.items.len + 1 > max_host_funcs) return error.TooManyHostFuncs;

        const copied = try self.alloc.dupe(u8, func.name);
        var copied_owned = false;
        errdefer if (!copied_owned) self.alloc.free(copied);
        try self.host_funcs.ensureUnusedCapacity(self.alloc, 1);

        if (existing) |hm| {
            const names = try self.alloc.alloc([]const u8, hm.func_names.len + 1);
            @memcpy(names[0..hm.func_names.len], hm.func_names);
            names[hm.func_names.len] = copied;
            copied_owned = true;
            self.alloc.free(hm.func_names);
            hm.func_names = names;
            self.host_funcs.appendAssumeCapacity(.{
                .type = func.type,
                .userdata = func.userdata,
                .func = func.func,
            });
            return;
        }

        try self.host_modules.ensureUnusedCapacity(self.alloc, 1);
        const names = try self.alloc.alloc([]const u8, 1);
        names[0] = copied;
        copied_owned = true;
        self.host_funcs.appendAssumeCapacity(.{
            .type = func.type,
            .userdata = func.userdata,
            .func = func.func,
        });
        self.host_modules.appendAssumeCapacity(.{
            .name = module_name,
            .func_start = self.host_funcs.items.len - 1,
            .func_names = names,
        });
    }

    fn findHostModule(self: *Engine, module_name: []const u8) ?*HostModule {
        for (self.host_modules.items) |*hm| {
            if (std.mem.eql(u8, hm.name, module_name)) return hm;
        }
        return null;
    }

    fn registerHostFuncs(self: *Engine, name: []const u8, funcs: []const HostFunc) Error!void {
        if (name.len == 0) return error.InvalidHostModule;
        if (std.mem.eql(u8, name, wasi_module_name)) return error.InvalidHostModule;
        for (self.host_modules.items) |hm| {
            if (std.mem.eql(u8, hm.name, name)) return error.InvalidHostModule;
        }
        if (self.host_funcs.items.len + funcs.len > max_host_funcs) return error.TooManyHostFuncs;

        const names = try self.alloc.alloc([]const u8, funcs.len);
        var names_init: usize = 0;
        errdefer {
            for (names[0..names_init]) |n| self.alloc.free(n);
            self.alloc.free(names);
        }
        for (funcs, 0..) |f, i| {
            if (f.name.len == 0) return error.InvalidHostModule;
            if (std.meta.stringToEnum(wasi.Fn, f.name) != null) return error.InvalidHostModule;
            for (names[0..i]) |prev| {
                if (std.mem.eql(u8, prev, f.name)) return error.InvalidHostModule;
            }
            names[i] = try self.alloc.dupe(u8, f.name);
            names_init = i + 1;
        }
        try self.host_funcs.ensureUnusedCapacity(self.alloc, funcs.len);
        try self.host_modules.ensureUnusedCapacity(self.alloc, 1);

        const start = self.host_funcs.items.len;
        for (funcs) |f| {
            self.host_funcs.appendAssumeCapacity(.{
                .type = f.type,
                .userdata = f.userdata,
                .func = f.func,
            });
        }
        self.host_modules.appendAssumeCapacity(.{
            .name = name,
            .func_start = start,
            .func_names = names,
        });
    }

    /// 登録済みカスタムホスト関数のレジストリ添字を名前で引く。
    /// 見つからなければ null。`host_modules` の添字と `func_names` の添字から
    /// 組み立てる（WASI 分の添字は含まない）。
    fn findHostFunc(self: *const Engine, module_name: []const u8, func_name: []const u8) ?u32 {
        for (self.host_modules.items) |hm| {
            if (!std.mem.eql(u8, hm.name, module_name)) continue;
            for (hm.func_names, 0..) |n, i| {
                if (std.mem.eql(u8, n, func_name)) return @intCast(hm.func_start + i);
            }
        }
        return null;
    }

    /// WASI の preopen ディレクトリを設定する（issue 0003）。
    /// `preopens` スライスは呼び出し側が所有し、`resumeFrom` まで有効であること。
    /// fd 3 以降に preopen が並び、既に開いていたファイル fd は閉じられる。
    pub fn setPreopens(self: *Engine, preopens: []const wasi.Preopen) Error!void {
        try self.wasi_ctx.setPreopens(preopens);
    }

    /// WASI の stdin データを設定する（issue 0007）。fd_read(0) が先頭から
    /// 読み出す。既存の stdin は置き換えられ、読み出し位置は 0 になる。
    pub fn setStdin(self: *Engine, data: []const u8) std.mem.Allocator.Error!void {
        try self.wasi_ctx.setStdin(data);
    }

    /// WASI の時計を差し替える（issue 0007）。`now_ns` は clockid を受け取り
    /// 現在時刻（ns）を返すホスト関数。null で実時刻に戻す。テストの
    /// 決定性や、zatta 側の仮想時刻に使う。
    pub fn setClock(self: *Engine, now_ns: ?*const fn (clock_id: u32) u64) void {
        self.wasi_ctx.now_ns = now_ns;
    }

    /// `random_get` の PRNG を固定シードにする（issue 0007）。null で OS
    /// エントロピー（初回 random_get 時にシード）に戻す。
    pub fn setRandomSeed(self: *Engine, seed: ?u64) void {
        self.wasi_ctx.prng_seed = seed;
        if (seed) |s| {
            self.wasi_ctx.prng = std.Random.DefaultPrng.init(s);
            self.wasi_ctx.prng_seeded = true;
        } else {
            self.wasi_ctx.prng_seeded = false;
        }
    }

    /// 実行リソース制限を設定する（issue 0002）。`invoke` / `run` の
    /// 呼び出しごとに適用される。`max_steps` は 1 回の invoke あたりの命令
    /// 実行予算で、呼び出しごとにリセットされる。`max_memory_bytes` は
    /// 全メモリのバイト数合計の上限で、インスタンス化と `memory.grow` の
    /// 両方に適用される（超過時は `error.MemoryLimitExceeded` /
    /// `memory.grow` は -1）。制限を解除するには null の `RunLimits` を渡す。
    pub fn setLimits(self: *Engine, limits: RunLimits) void {
        self.limits = limits;
        self.store.memory_cap = limits.max_memory_bytes;
    }

    /// 現在の実行時状態（Store + loaded + WasiCtx）を snapshot バイト列へ
    /// 直列化する。返り値は呼び出し側が `alloc.free` で解放する。
    ///
    /// ホスト関数のネイティブ実装は含まれない（`Code.host` の添字のみ）。
    /// カスタムホスト関数を使う Engine の復元では、`resumeFrom()` の後に
    /// 同じ順序で `registerHostModule()`（/ `addHostFunc()`）を呼び直すこと。
    pub fn snapshot(self: *const Engine, alloc: std.mem.Allocator) snap.SerializeError![]u8 {
        return snap.serializeEngine(alloc, &self.store, self.loaded.items, self.wasi_ctx);
    }

    /// issue 0008: ホスト任意のバイト列 `extra`（zatta の権限/エージェント状態の
    /// シリアライズ等）をヘッダに埋め込んで snapshot を取る。`resumeFromWith`
    /// の `options.extra` ではなく Engine の `extra()` で取り出せる。
    pub fn snapshotWith(self: *const Engine, alloc: std.mem.Allocator, host_extra: []const u8) snap.SerializeError![]u8 {
        return snap.serializeEngineWithExtra(alloc, &self.store, self.loaded.items, self.wasi_ctx, host_extra);
    }

    /// `resumeFrom` / `resumeFromWith` で復元された snapshot のホスト extra。
    /// Engine が所有する。snapshot に extra が無ければ空スライス。
    pub fn extra(self: *const Engine) []const u8 {
        return self.extra_bytes;
    }

    /// snapshot バイト列から新しい Engine を復元する。`run` / `invoke` を
    /// そのまま続行できる（グローバル・メモリ・stdout/stderr・exit_code・
    /// args/environ が保存される）。
    ///
    /// 復元直後は WASI のみが登録されている。snapshot がカスタムホスト関数の
    /// 添字を含む場合、`registerHostModule()` / `addHostFunc()` で同じ内容を
    /// 同じ順序で登録する必要がある（`Code.host` の添字は登録順で決まる）。
    /// 足りないと実行時に `error.InvalidHostFuncIndex`、型が異なると
    /// 未定義動作になるため、ホスト側で一致を保証すること。
    pub fn resumeFrom(alloc: std.mem.Allocator, bytes: []const u8) Error!Engine {
        return resumeFromWith(alloc, bytes, .{});
    }

    /// issue 0008: カスタムホストモジュールを再登録しつつ snapshot から復元する。
    /// `options.host_modules` は snapshot 時の `registerHostModule` と同じ順序で
    /// 渡す。復元後に各 `Code.host` の型が登録済み `FuncType` と両立するか
    /// 検証し、不一致なら `error.InvalidHostImport` で拒否する。
    pub fn resumeFromWith(alloc: std.mem.Allocator, bytes: []const u8, options: ResumeOptions) Error!Engine {
        var data = try snap.deserializeEngine(alloc, bytes);
        var data_owned_by_engine = false;
        errdefer if (!data_owned_by_engine) data.deinit();

        const ctx = try alloc.create(wasi.WasiCtx);
        var ctx_owned = false;
        errdefer if (!ctx_owned) alloc.destroy(ctx);
        ctx.* = .{
            .alloc = alloc,
            .args = data.args,
            .environ = data.environ,
            .stdin = listFromOwnedBytes(alloc, data.stdin),
            .stdin_pos = data.stdin_pos,
            .stdout = listFromOwnedBytes(alloc, data.stdout),
            .stderr = listFromOwnedBytes(alloc, data.stderr),
            .exit_code = data.exit_code,
            .prng = .{ .s = data.prng_s },
        };
        // fd テーブルを復元する（preopen スロットはホストが `setPreopens` で
        // 再バインドするまで preopen 添字のみ保持する）。`data.fds` の
        // 所有権はそのまま ctx へ移す（Engine.deinit が fds とファイル path を
        // 解放する）。Engine へのムーブ後は `data.deinit()` を呼ばない。
        ctx.fds = .empty;
        try ctx.fds.ensureTotalCapacity(alloc, data.fds.len);
        for (data.fds) |slot| {
            ctx.fds.appendAssumeCapacity(switch (slot) {
                .stdio => |n| .{ .stdio = n },
                .preopen => |pi| .{ .preopen = pi },
                .file => |f| .{ .file = .{
                    .path = f.path,
                    .read_only = f.read_only,
                    .writable = f.writable,
                    .pos = f.pos,
                    .data = f.data,
                } },
                .closed => null,
            });
        }
        alloc.free(data.fds);
        data.fds = &.{};

        var funcs: std.ArrayList(interp.HostFunc) = .empty;
        const wasi_funcs = wasi.hostFuncs(ctx);
        try funcs.ensureTotalCapacity(alloc, max_host_funcs);
        funcs.appendSliceAssumeCapacity(&wasi_funcs);

        const extra_bytes = data.extra;
        data.extra = &.{};
        const wasi_count: u32 = @intCast(wasi.hostFuncs(ctx).len);

        var engine = Engine{
            .alloc = alloc,
            .store = data.store,
            .wasi_ctx = ctx,
            .host_funcs = funcs,
            .host_modules = .empty,
            .loaded = data.loaded,
            .resume_arena = data.resume_arena,
            .extra_bytes = extra_bytes,
        };
        ctx_owned = true;
        data_owned_by_engine = true;
        errdefer engine.deinit();

        // issue 0008: カスタムホストモジュールを再登録する。
        for (options.host_modules) |hm| {
            engine.registerHostModule(hm.name, hm.funcs) catch |err| return err;
        }
        // issue 0008: Code.host の型が登録済み FuncType と両立するか検証する
        // （実行前の型整合チェック）。`host_modules` を渡さない `resumeFrom`
        // の場合は従来の「resume 後に registerHostModule する」流れを許すため
        // スキップする（登録しないまま実行すると InvalidHostFuncIndex）。
        if (options.host_modules.len != 0) {
            for (engine.store.funcs.items) |f| {
                switch (f.code) {
                    .host => |h| {
                        if (h < wasi_count) continue;
                        if (h >= engine.host_funcs.items.len) return error.InvalidHostFuncIndex;
                        if (!hostDeclaredTypeCompatible(engine.host_funcs.items[h].type, f.type)) {
                            return error.InvalidHostImport;
                        }
                    },
                    else => {},
                }
            }
        }
        return engine;
    }

    /// モジュールをデコードし、WASI および登録済みカスタムホストモジュールの
    /// インポートを解決してインスタンス化する。返す値はこの Engine 内での
    /// モジュールインデックス。
    ///
    /// `bytes` は参照を保持しない（デコード時に arena へコピーする）。
    /// 既定ではモジュール検証（issue 0006）を行い、不正なモジュールを
    /// `error.ValidationFailed` で拒否する。検証を無効にしたい場合は
    /// `loadWithOptions` に `.{ .validate = false }` を渡す。
    pub fn load(self: *Engine, bytes: []const u8) Error!u32 {
        return self.loadWithOptions(bytes, .{});
    }

    /// `load` のオプション指定版（issue 0006）。
    pub fn loadWithOptions(self: *Engine, bytes: []const u8, options: LoadOptions) Error!u32 {
        const module_idx: u32 = @intCast(self.loaded.items.len);

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();

        var d = decoder.Decoder.init(arena.allocator(), bytes);
        const m = try d.decode();
        if (options.validate) {
            var val = validator.Validator{ .alloc = self.alloc, .m = &m };
            defer val.deinit();
            val.validateModule() catch return error.ValidationFailed;
        }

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
    /// WASI preview1 と登録済みカスタムホストモジュールの関数インポートに対応する。
    fn resolveImports(self: *Engine, m: *const Module) Error![]const Extern {
        const imports = try self.alloc.alloc(Extern, m.imports.len);
        errdefer self.alloc.free(imports);
        for (m.imports, 0..) |imp, i| {
            imports[i] = try self.resolveImport(m, imp);
        }
        return imports;
    }

    fn resolveImport(self: *Engine, m: *const Module, imp: module.Import) Error!Extern {
        if (std.mem.eql(u8, imp.module, wasi_module_name)) return self.resolveWasiImport(m, imp);
        return self.resolveCustomImport(m, imp);
    }

    fn resolveWasiImport(self: *Engine, m: *const Module, imp: module.Import) Error!Extern {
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

    fn resolveCustomImport(self: *Engine, m: *const Module, imp: module.Import) Error!Extern {
        const type_idx: u32 = switch (imp.desc) {
            .func => |t| t,
            else => {
                // モジュールが登録されていなければ「未知モジュール」を優先して
                // 返す（未登録インポートは従来どおり明示的に拒否する）。
                if (!self.hasHostModule(imp.module)) return error.UnknownImportModule;
                return error.HostImportNotFunc;
            },
        };
        const host_idx = self.findHostFunc(imp.module, imp.name) orelse {
            if (!self.hasHostModule(imp.module)) return error.UnknownImportModule;
            return error.UnknownHostImport;
        };
        const func_type = m.funcType(type_idx) orelse return error.InvalidTypeIndex;
        const host_type = self.host_funcs.items[host_idx].type;
        if (!hostDeclaredTypeCompatible(host_type, func_type)) return error.HostImportTypeMismatch;

        const addr = try self.store.allocateFunc(.{
            .type = func_type,
            .code = .{ .host = host_idx },
        });
        return .{ .func = addr };
    }

    fn hasHostModule(self: *const Engine, module_name: []const u8) bool {
        for (self.host_modules.items) |hm| {
            if (std.mem.eql(u8, hm.name, module_name)) return true;
        }
        return false;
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
        // 非再入ガード（issue 0004）: 実行中に再入すると、外側の Interpreter の
        // スタックと共有 Store が壊れる。イベントは `queueEvent` で積み、
        // invoke が返った後に `drainEvents` で配送する。
        if (self.in_invoke) return error.ReentrantInvoke;
        self.in_invoke = true;
        defer self.in_invoke = false;

        const modules = try self.alloc.alloc(*const Module, self.loaded.items.len);
        defer self.alloc.free(modules);
        for (self.loaded.items, 0..) |*l, i| modules[i] = &l.module;

        const instances = try self.alloc.alloc(*const Instance, self.loaded.items.len);
        defer self.alloc.free(instances);
        for (self.loaded.items, 0..) |*l, i| instances[i] = &l.instance;

        var interpreter = Interpreter.init(self.alloc, &self.store, modules, instances, self.host_funcs.items);
        defer interpreter.deinit();
        interpreter.limits = self.limits;
        // max_memory_bytes は store.memory_cap としても保持している（setLimits）。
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

    /// イベントをキューに積む（issue 0004）。実行中（ホスト関数の中）でも
    /// 呼べる。引数とエクスポート名はコピーして所有する。配送は
    /// `drainEvents()` が invoke の外で順次行う。
    pub fn queueEvent(self: *Engine, module_idx: u32, export_name: []const u8, args: []const Value) std.mem.Allocator.Error!void {
        const name_copy = try self.alloc.dupe(u8, export_name);
        errdefer self.alloc.free(name_copy);
        const args_copy = try self.alloc.dupe(Value, args);
        errdefer self.alloc.free(args_copy);
        try self.events.append(self.alloc, .{ .module_idx = module_idx, .export_name = name_copy, .args = args_copy });
    }

    /// キューに積まれたイベントを順に wasm へ配送する（issue 0004）。
    /// 各イベントは通常の `invoke` と同じ非再入モデルで実行され、呼び出し
    /// ごとに `max_steps` などの制限がリセットされる。実行中に新しく積まれた
    /// イベントも末尾に追加されて順に処理される。最初のエラーで停止し、
    /// 未処理のイベントはキューに残る。
    pub fn drainEvents(self: *Engine) Error!void {
        var i: usize = 0;
        while (i < self.events.items.len) : (i += 1) {
            const ev = self.events.items[i];
            const result = try self.invoke(ev.module_idx, ev.export_name, ev.args);
            self.alloc.free(result);
        }
        for (self.events.items) |ev| {
            self.alloc.free(ev.export_name);
            self.alloc.free(ev.args);
        }
        self.events.clearRetainingCapacity();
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

    /// 符号付き LEB128（i32.const 等の即値に使う）。
    fn sleb(self: *Builder, x: i64) !void {
        var v = x;
        while (true) {
            const b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            try self.list.append(self.a, if (done) b else (b | 0x80));
            if (done) break;
        }
    }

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

/// カスタムホストモジュールの 1 関数 `(i32, i32) -> i32` をインポートし、
/// `_start` エクスポートで引数 (20, 22) で呼んで結果を捨てる最小モジュール。
/// type0 = (i32,i32)->i32（インポート）、type1 = ()->()（_start）。
fn buildCustomImportWasm(a: std.mem.Allocator, module_name: []const u8, func_name: []const u8) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // 型セクション: type0=(i32,i32)->i32, type1=()->()。
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.byte(0x60);
        try s.uleb(2);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(0);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // インポート: module_name.func_name として type0。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str(module_name);
        try s.str(func_name);
        try s.byte(0x00);
        try s.uleb(0);
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // 関数セクション: 1 個（start、type1）。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(1);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // エクスポート: "_start" (func 1 = インポート 0 の次)。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("_start");
        try s.byte(0x00);
        try s.uleb(1);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    // コードセクション: start 本体 = call add(20, 22); drop; end。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        var body = Builder{ .a = a };
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(20);
        try body.byte(0x41);
        try body.uleb(22);
        try body.byte(0x10);
        try body.uleb(0); // call 0 = add
        try body.byte(0x1a); // drop
        try body.byte(0x0b);
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }

    return b.list.toOwnedSlice(a);
}

/// (i32,i32)->i32 のホスト関数。`userdata` を `*i32` とみなし、
/// 加算結果にその値を足す（userdata が渡ることの確認用）。
fn hostAdd(ctx: interp.HostCtx, args: []const Value, results: []Value) interp.Error!void {
    const bias: i32 = if (ctx.userdata) |p| @as(*i32, @ptrCast(@alignCast(p))).* else 0;
    results[0] = .{ .i32 = args[0].i32 + args[1].i32 + bias };
}

/// () -> i32 のホスト関数（値 42 を返す）。
fn hostAnswer(_: interp.HostCtx, _: []const Value, results: []Value) interp.Error!void {
    results[0] = .{ .i32 = 42 };
}

/// () -> () のホスト関数 `userdata` のカウンタを +1 する。
fn hostTick(ctx: interp.HostCtx, _: []const Value, _: []Value) interp.Error!void {
    const c: *i32 = @ptrCast(@alignCast(ctx.userdata.?));
    c.* += 1;
}

/// () -> () の no-op ホスト関数（型不一致テスト用）。
fn hostNoop(_: interp.HostCtx, _: []const Value, _: []Value) interp.Error!void {}

test "engine resolves custom host module import and invokes it" {
    const a = testing.allocator;
    const wasm = try buildCustomImportWasm(a, "zatta", "add");
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    var bias: i32 = 100;
    try engine.registerHostModule("zatta", &.{
        .{ .name = "add", .type = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, .userdata = &bias, .func = hostAdd },
    });

    const module_idx = try engine.load(wasm);
    try engine.run(module_idx);
    // 20 + 22 + bias(100) = 142 が計算され、ホスト関数が userdata 付きで
    // 呼ばれた（結果は drop されるので終了コードで確認）。
    try testing.expectEqual(@as(?u32, 0), engine.exitCode());
    // 実行後の直接 invoke でも同じホスト関数が呼ばれる。
    const result = try engine.invoke(module_idx, "_start", &.{});
    defer engine.alloc.free(result);
    try testing.expectEqual(@as(usize, 0), result.len);
}

test "engine custom host func returns value to wasm" {
    const a = testing.allocator;
    // () -> i32 の type0 をインポートし、() -> i32 のエクスポートでそのまま返す。
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(1);
        try s.byte(0x7f);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("zatta");
        try s.str("answer");
        try s.byte(0x00);
        try s.uleb(0);
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(0);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("answer");
        try s.byte(0x00);
        try s.uleb(1);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        var body = Builder{ .a = a };
        try body.uleb(0);
        try body.byte(0x10);
        try body.uleb(0); // call import0
        try body.byte(0x0b);
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    const wasm = try b.list.toOwnedSlice(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "answer", .type = .{ .params = &.{}, .results = &.{.i32} }, .func = hostAnswer },
    });
    const module_idx = try engine.load(wasm);
    const result = try engine.invoke(module_idx, "answer", &.{});
    defer engine.alloc.free(result);
    try testing.expectEqual(@as(usize, 1), result.len);
    try testing.expectEqual(@as(i32, 42), result[0].i32);
}

test "engine rejects unknown custom module and unknown custom func" {
    const a = testing.allocator;
    const wasm = try buildCustomImportWasm(a, "zatta", "add");
    defer a.free(wasm);

    // 未登録モジュール: 従来どおり UnknownImportModule。
    var e1 = try Engine.init(a, &.{}, &.{});
    defer e1.deinit();
    try testing.expectError(error.UnknownImportModule, e1.load(wasm));

    // 登録済みモジュールだが未登録関数: UnknownHostImport。
    var e2 = try Engine.init(a, &.{}, &.{});
    defer e2.deinit();
    try e2.registerHostModule("zatta", &.{
        .{ .name = "other", .type = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, .func = hostAdd },
    });
    try testing.expectError(error.UnknownHostImport, e2.load(wasm));
    // 失敗したインポート解決の host 関数割り当ては巻き戻る。
    try testing.expectEqual(@as(usize, 0), e2.store.funcs.items.len);
}

test "engine rejects custom import with mismatched signature" {
    const a = testing.allocator;
    // モジュールは add(i32,i32)->i32 を宣言するが、登録した型は ()->()。
    const wasm = try buildCustomImportWasm(a, "zatta", "add");
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "add", .type = .{ .params = &.{}, .results = &.{} }, .func = hostNoop },
    });
    try testing.expectError(error.HostImportTypeMismatch, engine.load(wasm));
    try testing.expectEqual(@as(usize, 0), engine.store.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), engine.loaded.items.len);
}

test "engine addHostFunc registers incrementally and rejects duplicates" {
    const a = testing.allocator;
    const wasm = try buildCustomImportWasm(a, "zatta", "add");
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    // 1 関数ずつ登録し、同じモジュール名には追加されていく。
    try engine.addHostFunc("zatta", .{ .name = "first", .type = .{ .params = &.{}, .results = &.{} }, .func = hostNoop });
    try engine.addHostFunc("zatta", .{ .name = "add", .type = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, .func = hostAdd });
    // 重複・不正な登録は拒否される。
    try testing.expectError(error.InvalidHostModule, engine.addHostFunc("zatta", .{ .name = "add", .type = .{ .params = &.{}, .results = &.{} }, .func = hostNoop }));
    try testing.expectError(error.InvalidHostModule, engine.addHostFunc("zatta", .{ .name = "", .type = .{ .params = &.{}, .results = &.{} }, .func = hostNoop }));
    try testing.expectError(error.InvalidHostModule, engine.addHostFunc("zatta", .{ .name = "fd_write", .type = .{ .params = &.{}, .results = &.{} }, .func = hostNoop }));
    try testing.expectError(error.InvalidHostModule, engine.registerHostModule("zatta", &.{}));
    try testing.expectError(error.InvalidHostModule, engine.registerHostModule(wasi_module_name, &.{}));
    try testing.expectError(error.InvalidHostModule, engine.registerHostModule("", &.{}));

    // `addHostFunc` で登録した `add` が解決・実行できる。
    const module_idx = try engine.load(wasm);
    try engine.run(module_idx);
}

test "engine rejects host func registration beyond registry limit" {
    const a = testing.allocator;
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    const wasi_count = snap.enumFieldCount(wasi.Fn);
    const funcs = try a.alloc(HostFunc, max_host_funcs);
    defer a.free(funcs);
    for (funcs, 0..) |*f, i| {
        var buf: [8]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "f{d}", .{i});
        f.* = .{
            .name = try a.dupe(u8, name),
            .type = .{ .params = &.{}, .results = &.{} },
            .func = hostNoop,
        };
    }
    defer for (funcs) |f| a.free(f.name);

    // ちょうど上限に収まる場合は成功する。
    try engine.registerHostModule("full", funcs[0 .. max_host_funcs - wasi_count]);
    // 追加の 1 個は上限超過で拒否される。
    try testing.expectError(error.TooManyHostFuncs, engine.addHostFunc("extra", funcs[0]));
    try testing.expectError(error.TooManyHostFuncs, engine.registerHostModule("extra", funcs[0..1]));
}

/// 無限ループ (loop br 0) を実行する _start だけを持つモジュール。
fn buildLoopWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // 型: ()->()
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(0);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // 関数: 1 個
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(0);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // エクスポート: _start (func 0)
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("_start");
        try s.byte(0x00);
        try s.uleb(0);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // コード: loop; br 0; end; end
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        var body = Builder{ .a = a };
        try body.uleb(0);
        try body.byte(0x03); // loop
        try body.byte(0x40); // void block type
        try body.byte(0x0C); // br
        try body.uleb(0);
        try body.byte(0x0B); // end loop
        try body.byte(0x0B); // end func
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    return b.list.toOwnedSlice(a);
}

test "engine step limit stops infinite loop and engine stays usable" {
    const a = testing.allocator;
    const wasm = try buildLoopWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    const module_idx = try engine.load(wasm);
    // 制限なしだと無限ループになるが、max_steps で止まる。
    engine.setLimits(.{ .max_steps = 1000 });
    try testing.expectError(error.StepLimitExceeded, engine.run(module_idx));
    // 停止後も Engine の状態は健全で snapshot を取れる（invoke が例外を
    // 返してもスタック・フレームは次の invoke でリセットされる）。
    const saved = try engine.snapshot(a);
    defer a.free(saved);
    try testing.expect(saved.len > 0);
    // 予算は invoke ごとにリセットされる。
    try testing.expectError(error.StepLimitExceeded, engine.invoke(module_idx, "_start", &.{}));
}

test "engine memory cap rejects module exceeding cap" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, false);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    // hello world は 1 ページ (64KiB) のメモリを宣言している。
    engine.setLimits(.{ .max_memory_bytes = 1024 });
    try testing.expectError(error.MemoryLimitExceeded, engine.load(wasm));
}

/// engine.zig テスト用の一時ディレクトリ（.zig-cache/tmp 配下）。
const TestTmpDir = struct {
    path: []u8,
    fn init(alloc: std.mem.Allocator) !TestTmpDir {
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
    fn deinit(self: *TestTmpDir, alloc: std.mem.Allocator) void {
        var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer t.deinit();
        const io = t.io();
        std.Io.Dir.cwd().deleteTree(io, self.path) catch {};
        alloc.free(self.path);
    }
};

fn readTestHostFile(alloc: std.mem.Allocator, dir_path: []const u8, name: []const u8) ![]u8 {
    var t = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer t.deinit();
    const io = t.io();
    var d = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer d.close(io);
    return d.readFileAlloc(io, name, alloc, .unlimited);
}

/// WASI の preopen でファイルを作成・書き込み・読み出しするテスト用 wasm。
/// インポート: path_open(0), fd_write(1), fd_seek(2), fd_read(3), fd_close(4)。
/// エクスポート: run() -> i32 (0 成功, 負はエラー)。メモリ 1 ページ。
pub fn buildFsWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // 型: 0: (i32,i32,i32,i32,i32,i64,i64,i32,i32)->i32 path_open
    //     1: (i32,i32,i32,i32)->i32 fd_write/fd_read
    //     2: (i32,i64,i32,i32)->i32 fd_seek
    //     3: (i32)->i32 fd_close
    //     4: ()->i32 run
    {
        var s = Builder{ .a = a };
        try s.uleb(5);
        // type0
        try s.byte(0x60);
        try s.uleb(9);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7e);
        try s.byte(0x7e);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        // type1
        try s.byte(0x60);
        try s.uleb(4);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        // type2
        try s.byte(0x60);
        try s.uleb(4);
        try s.byte(0x7f);
        try s.byte(0x7e);
        try s.byte(0x7f);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        // type3
        try s.byte(0x60);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.uleb(1);
        try s.byte(0x7f);
        // type4
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(1);
        try s.byte(0x7f);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // インポート: wasi_snapshot_preview1.{path_open(0), fd_write(1), fd_seek(2), fd_read(3), fd_close(4)}
    {
        var s = Builder{ .a = a };
        try s.uleb(5);
        try s.str(wasi_module_name);
        try s.str("path_open");
        try s.byte(0x00);
        try s.uleb(0);
        try s.str(wasi_module_name);
        try s.str("fd_write");
        try s.byte(0x00);
        try s.uleb(1);
        try s.str(wasi_module_name);
        try s.str("fd_seek");
        try s.byte(0x00);
        try s.uleb(2);
        try s.str(wasi_module_name);
        try s.str("fd_read");
        try s.byte(0x00);
        try s.uleb(1);
        try s.str(wasi_module_name);
        try s.str("fd_close");
        try s.byte(0x00);
        try s.uleb(3);
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // 関数: run(): type4
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(4);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // メモリ 1 ページ
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x00);
        try s.uleb(1);
        try b.byte(5);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // エクスポート: run (func 5 = path_open..fd_close + 定義 0)
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("run");
        try s.byte(0x00);
        try s.uleb(5);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // データ: "hello.txt\0hello!" をオフセット 1000 に配置。
    {
        const data = "hello.txt\x00hello!\x00\x00\x00\x00";
        var s = Builder{ .a = a };
        try s.uleb(1); // count
        try s.byte(0x00); // flag: active mem 0
        try s.byte(0x41);
        try s.sleb(1000);
        try s.byte(0x0b);
        try s.uleb(data.len);
        try s.list.appendSlice(a, data);
        try b.byte(11);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // コード: run 本体
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        var body = Builder{ .a = a };
        try body.uleb(0);
        // path_open(fd=3, dirflags=0, path=1000, path_len=9, oflags=creat(1), base=(1<<6)|(1<<1)=66, inh=0, fdflags=0, opened_fd=2000)
        try body.byte(0x41);
        try body.uleb(3);
        try body.byte(0x41);
        try body.uleb(0);
        try body.byte(0x41);
        try body.sleb(1000);
        try body.byte(0x41);
        try body.uleb(9);
        try body.byte(0x41);
        try body.uleb(1);
        try body.byte(0x42);
        try body.sleb(66);
        try body.byte(0x42);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(2000);
        try body.byte(0x10);
        try body.uleb(0); // call path_open
        try body.byte(0x1a); // drop errno
        // fd_write(fd=mem[2000], iovs=3000, iovs_len=1, nwritten=3008)
        try body.byte(0x41);
        try body.uleb(3000);
        try body.byte(0x41);
        try body.uleb(1010);
        try body.byte(0x36);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(3004);
        try body.byte(0x41);
        try body.uleb(6);
        try body.byte(0x36);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(2000);
        try body.byte(0x28);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(3000);
        try body.byte(0x41);
        try body.uleb(1);
        try body.byte(0x41);
        try body.uleb(3008);
        try body.byte(0x10);
        try body.uleb(1); // call fd_write
        try body.byte(0x1a);
        // fd_seek(fd, 0, 0, 3012)
        try body.byte(0x41);
        try body.uleb(2000);
        try body.byte(0x28);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x42);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(3012);
        try body.byte(0x10);
        try body.uleb(2); // call fd_seek
        try body.byte(0x1a);
        // fd_read(fd, iovs=3200 (buf=3500,len=64), 1, nread=3216)
        try body.byte(0x41);
        try body.uleb(3200);
        try body.byte(0x41);
        try body.uleb(3500);
        try body.byte(0x36);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(3204);
        try body.byte(0x41);
        try body.sleb(64);
        try body.byte(0x36);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(2000);
        try body.byte(0x28);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x41);
        try body.uleb(3200);
        try body.byte(0x41);
        try body.uleb(1);
        try body.byte(0x41);
        try body.uleb(3216);
        try body.byte(0x10);
        try body.uleb(3); // call fd_read
        try body.byte(0x1a);
        // fd_close(fd)
        try body.byte(0x41);
        try body.uleb(2000);
        try body.byte(0x28);
        try body.uleb(0);
        try body.uleb(0);
        try body.byte(0x10);
        try body.uleb(4); // call fd_close
        try body.byte(0x1a);
        // 戻り値 0
        try body.byte(0x41);
        try body.uleb(0);
        try body.byte(0x0b);
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    return b.list.toOwnedSlice(a);
}

test "engine wasi preopen: wasm module writes and reads a file" {
    const a = testing.allocator;
    var tmp = try TestTmpDir.init(a);
    defer tmp.deinit(a);
    const wasm = try buildFsWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.setPreopens(&.{.{ .host_path = tmp.path, .guest_path = "/", .read_only = false }});
    const idx = try engine.load(wasm);
    const r = try engine.invoke(idx, "run", &.{});
    defer engine.alloc.free(r);
    try testing.expectEqual(@as(i32, 0), r[0].i32);

    // ホスト FS に hello.txt が書かれている。
    const host = try readTestHostFile(a, tmp.path, "hello.txt");
    defer a.free(host);
    try testing.expectEqualStrings("hello!", host);
}

test "engine wasi preopen: read-only preopen blocks file creation" {
    const a = testing.allocator;
    var tmp = try TestTmpDir.init(a);
    defer tmp.deinit(a);
    const wasm = try buildFsWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    // 書き込み不可の preopen で path_open(creat) が rofs で拒否され、
    // fd_write も badf になる。run は最後に 0 を返すので、
    // 直接ホスト関数の Errno を検証するため wasi.zig 側のテストに任せる。
    try engine.setPreopens(&.{.{ .host_path = tmp.path, .guest_path = "/", .read_only = true }});
    const idx = try engine.load(wasm);
    const r = try engine.invoke(idx, "run", &.{});
    defer engine.alloc.free(r);
    try testing.expectEqual(@as(i32, 0), r[0].i32);
    // ファイルは作られていない。
    try testing.expectError(error.FileNotFound, readTestHostFile(a, tmp.path, "hello.txt"));
}

/// () -> i32 をインポートし、呼ばれた回数を返すエクスポート `count` を持つ
/// テスト用モジュール。host 関数 `zatta.on_hit` が呼ばれるたびに userdata の
/// カウンタを加算する。
fn buildEventCounterWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // 型: type0 = ()->() (import), type1 = ()->i32 (count), type2 = (i32)->() (on_event)
    {
        var s = Builder{ .a = a };
        try s.uleb(3);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(0);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.byte(0x60);
        try s.uleb(1);
        try s.byte(0x7f);
        try s.uleb(0);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // インポート: zatta.on_hit : type0
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("zatta");
        try s.str("on_hit");
        try s.byte(0x00);
        try s.uleb(0);
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // 関数: 2 個（count: type1, on_event: type2）
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.uleb(1);
        try s.uleb(2);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // グローバル: counter i32 mutable 0
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x7f);
        try s.byte(0x01);
        try s.byte(0x41);
        try s.uleb(0);
        try s.byte(0x0b);
        try b.byte(6);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // エクスポート: count -> func 1, on_event -> func 2
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.str("count");
        try s.byte(0x00);
        try s.uleb(1);
        try s.str("on_event");
        try s.byte(0x00);
        try s.uleb(2);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // コード
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        // count: global.get 0; end
        {
            var body = Builder{ .a = a };
            try body.uleb(0);
            try body.byte(0x23);
            try body.uleb(0);
            try body.byte(0x0b);
            try s.uleb(body.list.items.len);
            try s.list.appendSlice(a, body.list.items);
            body.list.deinit(a);
        }
        // on_event(arg): call on_hit; global.set counter = counter + 1
        {
            var body = Builder{ .a = a };
            try body.uleb(0);
            try body.byte(0x10);
            try body.uleb(0); // call on_hit
            try body.byte(0x23);
            try body.uleb(0);
            try body.byte(0x41);
            try body.uleb(1);
            try body.byte(0x6a);
            try body.byte(0x24);
            try body.uleb(0);
            try body.byte(0x0b);
            try s.uleb(body.list.items.len);
            try s.list.appendSlice(a, body.list.items);
            body.list.deinit(a);
        }
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    return b.list.toOwnedSlice(a);
}

fn hostHit(_: interp.HostCtx, _: []const Value, _: []Value) interp.Error!void {}

test "engine sequential event model: queueEvent and drainEvents deliver after invoke" {
    const a = testing.allocator;
    const wasm = try buildEventCounterWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "on_hit", .type = .{ .params = &.{}, .results = &.{} }, .func = hostHit },
    });
    const idx = try engine.load(wasm);

    // ホストはイベントをキューに積み、invoke が返った後に配送する。
    try engine.queueEvent(idx, "on_event", &.{.{ .i32 = 1 }});
    try engine.queueEvent(idx, "on_event", &.{.{ .i32 = 2 }});
    try engine.drainEvents();
    const r = try engine.invoke(idx, "count", &.{});
    defer engine.alloc.free(r);
    try testing.expectEqual(@as(i32, 2), r[0].i32);
}

test "engine rejects reentrant invoke from inside a host function" {
    const a = testing.allocator;
    const wasm = try buildEventCounterWasm(a);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    const Reenter = struct {
        var g: ?*Engine = null;
        var saw_reentrant: bool = false;
        fn onHit(_: interp.HostCtx, _: []const Value, _: []Value) interp.Error!void {
            // 実行中に同じ Engine を再入 invoke すると ReentrantInvoke。
            if (g) |e| {
                if (e.invoke(0, "count", &.{})) |_| {
                    // ここに来たら再入が拒否されなかった（バグ）。
                } else |err| {
                    if (err == error.ReentrantInvoke) saw_reentrant = true;
                }
            }
        }
    };
    Reenter.g = &engine;
    try engine.registerHostModule("zatta", &.{
        .{ .name = "on_hit", .type = .{ .params = &.{}, .results = &.{} }, .func = Reenter.onHit },
    });
    const idx = try engine.load(wasm);
    try engine.queueEvent(idx, "on_event", &.{.{ .i32 = 1 }});
    try engine.drainEvents();
    try testing.expect(Reenter.saw_reentrant);
}

test "engine load validates modules and rejects type mismatch" {
    const a = testing.allocator;
    // ()->i32 の関数で i64.const を結果として返す（型不一致）。
    const bad = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00,
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x42, 0x01, 0x0B, // i64.const 1; end
    };
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try testing.expectError(error.ValidationFailed, engine.load(&bad));
    // validate=false では検証を飛ばして読み込める（既存挙動の互換）。
    _ = try engine.loadWithOptions(&bad, .{ .validate = false });
}

test "engine snapshotWith extra round-trips and resumeFromWith re-registers host modules" {
    const a = testing.allocator;
    const wasm = try buildCounterWithHostCallWasm(a);
    defer a.free(wasm);

    var calls: i32 = 0;
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "tick", .type = .{ .params = &.{}, .results = &.{} }, .userdata = &calls, .func = hostTick },
    });
    const idx = try engine.load(wasm);
    const r1 = try engine.invoke(idx, "bump", &.{});
    defer engine.alloc.free(r1);
    try testing.expectEqual(@as(i32, 1), r1[0].i32);

    // ホスト状態（zatta の権限等を想定）を extra として埋め込む。
    const extra = "{\"agent\":42}";
    const saved = try engine.snapshotWith(a, extra);
    defer a.free(saved);

    var calls2: i32 = 10;
    var e2 = try Engine.resumeFromWith(a, saved, .{ .host_modules = &.{
        .{ .name = "zatta", .funcs = &.{
            .{ .name = "tick", .type = .{ .params = &.{}, .results = &.{} }, .userdata = &calls2, .func = hostTick },
        } },
    } });
    defer e2.deinit();
    // extra が取り出せる。
    try testing.expectEqualStrings(extra, e2.extra());
    // ホスト関数が再バインドされ呼べる。
    const r2 = try e2.invoke(idx, "bump", &.{});
    defer e2.alloc.free(r2);
    try testing.expectEqual(@as(i32, 2), r2[0].i32);
    try testing.expectEqual(@as(i32, 11), calls2);
}

test "engine resumeFromWith rejects host function type mismatch" {
    const a = testing.allocator;
    const wasm = try buildCounterWithHostCallWasm(a);
    defer a.free(wasm);

    var calls: i32 = 0;
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "tick", .type = .{ .params = &.{}, .results = &.{} }, .userdata = &calls, .func = hostTick },
    });
    const idx = try engine.load(wasm);
    const r1 = try engine.invoke(idx, "bump", &.{});
    defer engine.alloc.free(r1);
    const saved = try engine.snapshot(a);
    defer a.free(saved);

    // 同じ順序で登録するが型が違う（i32 引数付き）と拒否される。
    var e2 = Engine.resumeFromWith(a, saved, .{ .host_modules = &.{
        .{ .name = "zatta", .funcs = &.{
            .{ .name = "tick", .type = .{ .params = &.{.i32}, .results = &.{} }, .userdata = &calls, .func = hostNoop },
        } },
    } });
    try testing.expectError(error.InvalidHostImport, e2);
    if (e2) |*e| e.deinit() else |_| {}
}

test "engine resumeFrom rejects snapshot with mismatched engine version" {
    const a = testing.allocator;
    const wasm = try buildHelloWasm(a, false);
    defer a.free(wasm);

    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    _ = try engine.load(wasm);
    const saved = try engine.snapshot(a);
    defer a.free(saved);

    // コピーして engine_version セクションを書き換える（同じ長さで "9.9.9"）。
    const mut = try a.dupe(u8, saved);
    defer a.free(mut);
    const cur = snap.engine_version;
    if (std.mem.indexOf(u8, mut, cur)) |pos| {
        // ヘッダの engine_version データ部を破壊する（長さは同じ）。
        mut[pos] = '9';
    }
    try testing.expectError(error.EngineVersionMismatch, Engine.resumeFrom(a, mut));
}

test "engine snapshot and resume rebinds custom host functions" {
    const a = testing.allocator;
    // グローバル counter を 1 足して返すエクスポート。ホスト関数の呼び出しで
    // 呼ばれた回数を数える。snapshot → resume 後も同じホスト関数を呼べる。
    const wasm = try buildCounterWithHostCallWasm(a);
    defer a.free(wasm);

    var calls: i32 = 0;
    var engine = try Engine.init(a, &.{}, &.{});
    defer engine.deinit();
    try engine.registerHostModule("zatta", &.{
        .{ .name = "tick", .type = .{ .params = &.{}, .results = &.{} }, .userdata = &calls, .func = hostTick },
    });
    const idx = try engine.load(wasm);
    const r1 = try engine.invoke(idx, "bump", &.{});
    defer engine.alloc.free(r1);
    try testing.expectEqual(@as(i32, 1), r1[0].i32);
    try testing.expectEqual(@as(i32, 1), calls);

    const saved = try engine.snapshot(a);
    defer a.free(saved);

    // resume 後は同じ順序でホストモジュールを再登録する。
    var calls2: i32 = 10;
    var e2 = try Engine.resumeFrom(a, saved);
    defer e2.deinit();
    // 再登録前はレジストリ範囲外なので、実行は明示的エラーになる。
    try testing.expectError(error.InvalidHostFuncIndex, e2.invoke(idx, "bump", &.{}));
    try e2.registerHostModule("zatta", &.{
        .{ .name = "tick", .type = .{ .params = &.{}, .results = &.{} }, .userdata = &calls2, .func = hostTick },
    });
    const r2 = try e2.invoke(idx, "bump", &.{});
    defer e2.alloc.free(r2);
    // グローバル counter は 1 → 2、新しい userdata のホスト関数が呼ばれる。
    try testing.expectEqual(@as(i32, 2), r2[0].i32);
    try testing.expectEqual(@as(i32, 11), calls2);
}

/// グローバル counter(i32, mutable, 初期値 0) と、`zatta.tick` を呼んで
/// counter を +1 して返す `bump` エクスポートを持つモジュール。
fn buildCounterWithHostCallWasm(a: std.mem.Allocator) ![]u8 {
    var b = Builder{ .a = a };
    try b.list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    // 型: type0 = ()->(), type1 = ()->i32（bump）。
    {
        var s = Builder{ .a = a };
        try s.uleb(2);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(0);
        try s.byte(0x60);
        try s.uleb(0);
        try s.uleb(1);
        try s.byte(0x7f);
        try b.byte(1);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // インポート: zatta.tick : type0。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("zatta");
        try s.str("tick");
        try s.byte(0x00);
        try s.uleb(0);
        try b.byte(2);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // 関数: 1 個（bump : type1）。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.uleb(1);
        try b.byte(3);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // グローバル: i32 mutable 初期値 0。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.byte(0x7f);
        try s.byte(0x01);
        try s.byte(0x41);
        try s.uleb(0);
        try s.byte(0x0b);
        try b.byte(6);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // エクスポート: bump (func 1 = import 0 の次)。
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        try s.str("bump");
        try s.byte(0x00);
        try s.uleb(1);
        try b.byte(7);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    // コード: call tick; global.get 0; i32.const 1; i32.add; global.set 0; global.get 0; end
    {
        var s = Builder{ .a = a };
        try s.uleb(1);
        var body = Builder{ .a = a };
        try body.uleb(0);
        try body.byte(0x10);
        try body.uleb(0); // call tick
        try body.byte(0x23);
        try body.uleb(0); // global.get 0
        try body.byte(0x41);
        try body.uleb(1); // i32.const 1
        try body.byte(0x6a); // i32.add
        try body.byte(0x24);
        try body.uleb(0); // global.set 0
        try body.byte(0x23);
        try body.uleb(0); // global.get 0
        try body.byte(0x0b);
        try s.uleb(body.list.items.len);
        try s.list.appendSlice(a, body.list.items);
        body.list.deinit(a);
        try b.byte(10);
        try b.uleb(s.list.items.len);
        try b.list.appendSlice(a, s.list.items);
        s.list.deinit(a);
    }
    return b.list.toOwnedSlice(a);
}

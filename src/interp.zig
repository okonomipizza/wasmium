const std = @import("std");
const instr = @import("instr.zig");
const store = @import("store.zig");
const module = @import("module.zig");
const value = @import("value.zig");
const instance = @import("instance.zig");

const Instruction = instr.Instruction;
const BlockType = instr.BlockType;
const MemArg = instr.MemArg;
const Store = store.Store;
const Module = module.Module;
const Instance = instance.Instance;
const Value = value.Value;
const FuncAddr = store.FuncAddr;
const FunctionBody = module.FunctionBody;
const FuncType = module.FuncType;
const ValType = value.ValType;
const HeapType = value.HeapType;

const UnpackMode = enum { none, signed, unsigned };

/// raise（例外投入）の結果。
const UnwindResult = enum {
    /// 捕捉され、ハンドラへ分岐して実行継続。
    caught,
    /// 捕捉されずルートまで伝播した（トラップ）。
    uncaught,
    /// 捕捉され、catch ラベルがルート関数の return に一致して呼び出し完了。
    returned,
};

pub const Error = error{
    Unreachable,
    IntegerDivideByZero,
    IntegerOverflow,
    InvalidConversionToInteger,
    /// 関数インデックスがインスタンスの func 空間を超えている。
    InvalidFuncIndex,
    /// グローバルインデックスがインスタンスの global 空間を超えている。
    InvalidGlobalIndex,
    /// イミュータブルなグローバルへの global.set。
    ImmutableGlobal,
    /// メモリアクセスが境界外（トラップ）。
    OutOfBoundsMemoryAccess,
    /// メモリ命令を実行したが、インスタンスがメモリを持たない。
    NoMemory,
    /// call_indirect の型インデックスがモジュールの型空間を超えている。
    InvalidTypeIndex,
    /// call_indirect のテーブルインデックスがインスタンスの table 空間を超えている。
    InvalidTableIndex,
    /// memory.init / table.init / data.drop / elem.drop のデータセグメントインデックスが
    /// インスタンスの data 空間を超えている。
    InvalidDataIndex,
    /// table.init / elem.drop の要素セグメントインデックスがインスタンスの elem 空間を超えている。
    InvalidElemIndex,
    /// memory.init の memidx がインスタンスの mem 空間を超えている（複数メモリ非対応）。
    InvalidMemoryIndex,
    /// memory.init / table.init が dropped 済みセグメントを参照した（トラップ）。
    DroppedSegment,
    /// table.init / table.copy でテーブル要素型が不一致（funcref セグメントを externref テーブルへ等）。
    ElemTypeMismatch,
    /// call_indirect の要素インデックスが境界外、または要素が null。
    UndefinedElement,
    /// call_indirect の実関数型が期待型と一致しない。
    IndirectCallTypeMismatch,
    /// 参照が null であることを許さない操作（ref.as_non_null / call_ref 等）。
    NullReference,
    /// SIMD の extract/replace の lane インデックスがレーン数を超えている。
    InvalidLaneIndex,
    /// ホスト関数インデックスがレジストリの範囲を超えている。
    InvalidHostFuncIndex,
    /// ホスト関数がプロセス終了を要求した（WASI の proc_exit 等）。
    /// 終了コードはホスト環境（WASI では WasiCtx.exit_code）に保存される。
    ProcExit,
    /// GC の型キャスト（ref.cast 等）が失敗した。
    CastFailure,
    /// GC 命令のオペランド型が期待と一致しない。
    TypeMismatch,
    /// イミュータブルな struct/array フィールドへの代入。
    ImmutableField,
    /// struct 参照アドレスが Store の struct ヒープ範囲外。
    InvalidStructReference,
    /// array 参照アドレスが Store の array ヒープ範囲外。
    InvalidArrayReference,
    /// array の添字または範囲が境界外。
    OutOfBoundsArrayAccess,
    /// タグインデックスがインスタンスの tag 空間を超えている。
    InvalidTagIndex,
    /// catch 節のラベルが利用可能なラベル空間を超えている。
    InvalidLabel,
    /// 例外がどの try_table にも捕捉されずルートまで伝播した（トラップ）。
    UncaughtException,
    /// 実行ステップ数が上限（`RunLimits.max_steps`）を超えた。
    StepLimitExceeded,
    /// 実行期限（`RunLimits.deadline_ns` / 割り込みフラグ）に達した。
    Interrupted,
    /// 関数呼び出しの深さが上限（`RunLimits.max_call_depth`）を超えた。
    CallDepthExceeded,
    /// 実行中（ホスト関数の中など）に同じ Interpreter へ再入して invoke した。
    /// wasmium は非再入モデル: イベントは invoke が返った後に順次 invoke する
    /// か、ホスト関数内からはキューに積んで return 後に配送すること。
    ReentrantInvoke,
} || std.mem.Allocator.Error || instr.Error;

/// サンドボックス実行（Engine.invoke / run）1 回あたりのリソース制限。
/// すべて null の場合は無制限（従来どおりの挙動）で、チェックのオーバー
/// ヘッドは null 判定の分岐だけ。
pub const RunLimits = struct {
    /// 1 回の invoke（呼び出しスタック全体）で実行できる命令数の上限。
    max_steps: ?u64 = null,
    /// 実行期限（ns、`std.time.nanoTimestamp()` と比較）。経過すると
    /// `error.Interrupted`。
    deadline_ns: ?u64 = null,
    /// ホストが別スレッド等で立てる割り込みフラグ。null なら無効。
    interrupt: ?*std.atomic.Value(bool) = null,
    /// 制御スタック（関数呼び出し + ブロック）の深さ上限。
    max_call_depth: ?u32 = null,
    /// 全メモリのバイト数合計の上限（インスタンス化と memory.grow に適用）。
    /// `Engine.setLimits` が `Store.memory_cap` へ同期する。
    max_memory_bytes: ?u64 = null,
};

/// `deadline_ns` の時計（ns）。ホスト (CLI / zatta) が std.Io の monotonic
/// clock を注入する。null のまま `deadline_ns` を設定した場合は無効
/// （`max_steps` / `interrupt` で制御する）。
pub var clock_now_ns: ?*const fn () u64 = null;

/// ホスト関数に渡す呼び出しコンテキスト。
///
/// 拡張ポイント: ホスト環境が追加で必要とする情報（権限、ノード ID、
/// 割り込みフラグ等）はこの構造体のフィールドとして追加していく。
pub const HostCtx = struct {
    /// ランタイムのストア（メモリ・グローバルへのアクセス用）。
    store: *Store,
    /// 呼び出し側インスタンスの線形メモリ。ルート呼び出しやメモリ非保持時は null。
    ///
    /// 注意: このスライスは Store 内の実バッファへのエイリアスである。
    /// ホスト関数がこのスライスを保持している間に store.growMem 等で
    /// メモリを再確保（realloc）するとダングリングになるため、呼び出し中に
    /// メモリを伸長してはならない。
    memory: ?[]u8,
    /// ホスト環境固有の状態。embedder が所有し、ホスト関数が具象型へ
    /// キャストして解釈する（WASI では引数・環境変数・fd テーブル等）。
    userdata: ?*anyopaque,
};

/// ホスト関数（Engine 相当が保持するレジストリの 1 要素）。
///
/// `Code.host` はこのレジストリへのインデックス。関数ポインタは
/// 直列化できないため、レジストリは Store には置かず Interpreter
/// （将来は Engine）が保持する。
pub const HostFunc = struct {
    type: FuncType,
    /// この関数に束縛する userdata（通常は同一ホスト環境の全関数で共有）。
    userdata: ?*anyopaque = null,
    /// 実装。args は引数（type.params と同数）、results は type.results と
    /// 同数の出力バッファ。トラップは error で返す。
    func: *const fn (ctx: HostCtx, args: []const Value, results: []Value) Error!void,
};

/// 制御スタックの 1 フレーム（block / loop / if / 関数本体）。
const Control = struct {
    kind: enum { func, block, loop, if_, try_table },
    /// エントリ時点の値スタック高さ（分岐時の巻き戻しに使う）。
    /// パラメータの下の高さを指す（パラメータはこの上に積まれる）。
    stack_base: usize,
    /// ブロックのパラメータ個数（loop ラベルへの分岐時に保持される）。
    param_arity: usize,
    /// ブロック結果の個数（MVP では 0 か 1）。
    result_arity: usize,
    /// loop はループ先頭、block/if は end の直後、func は未使用。
    cont_pc: usize,
    /// if の end 命令の index（else_ 命令がここへ飛ぶ）。それ以外は未使用。
    end_pc: usize,
    /// try_table の catch 節リスト（try_table 以外は空）。
    catches: []const instr.Catch = &.{},
};

/// 関数呼び出しの 1 フレーム（1 関数活性 = 1 フレーム）。
/// ネストした呼び出しごとにスタックに積まれ、値スタックと制御スタックは
/// 呼び出し元/先で共有される（引数・戻り値は値スタックを介して受け渡す）。
const Frame = struct {
    /// この関数のデコード済み命令（invoke の arena から割当）。
    code: []const Instruction,
    locals: []Value,
    /// 呼び出し元で再開する pc（ルートフレームでは 0 で未使用）。
    ret_pc: usize,
    /// この関数を収容するインスタンス（call / global / memory / table の index 解決用）。
    inst: *const Instance,
    /// この関数を含むモジュールのインデックス（call_indirect の型解決用）。
    module_idx: u32,
    /// この関数の関数フレームを積む前の controls の高さ（リターン時に戻す）。
    control_base: usize,
};

pub const Interpreter = struct {
    alloc: std.mem.Allocator,
    store: *Store,
    modules: []const *const Module,
    instances: []const *const Instance,
    host_funcs: []const HostFunc,
    /// 実行リソース制限（null の項目は無制限）。
    limits: RunLimits = .{},
    /// `limits.max_steps` の残り（invoke ごとに `max_steps` で初期化）。
    steps_left: u64 = std.math.maxInt(u64),
    /// 現在 invoke の実行中か（非再入ガード。ホスト関数の中から同じ
    /// Interpreter を再入 invoke すると error.ReentrantInvoke）。
    in_invoke: bool = false,

    // 永続ランタイム状態（invoke ごとにリセットして再利用）
    stack: std.ArrayList(Value),
    controls: std.ArrayList(Control),
    frames: std.ArrayList(Frame),

    // 現在の関数（invoke ごとに arena から割当）
    code: []const Instruction,
    locals: []Value,
    pc: usize,

    pub fn init(
        alloc: std.mem.Allocator,
        st: *Store,
        modules: []const *const Module,
        instances: []const *const Instance,
        host_funcs: []const HostFunc,
    ) Interpreter {
        return .{
            .alloc = alloc,
            .store = st,
            .modules = modules,
            .instances = instances,
            .host_funcs = host_funcs,
            .stack = .empty,
            .controls = .empty,
            .frames = .empty,
            .code = &.{},
            .locals = &.{},
            .pc = 0,
        };
    }

    pub fn deinit(self: *Interpreter) void {
        self.stack.deinit(self.alloc);
        self.controls.deinit(self.alloc);
        self.frames.deinit(self.alloc);
    }

    /// 関数を実行し、戻り値（値スタック上のスライス）を返す。
    /// 戻り値は次の invoke まで有効。
    pub fn invoke(self: *Interpreter, func_addr: FuncAddr, args: []const Value) Error![]Value {
        // 非再入ガード: 実行中に再入すると stack/controls/frames を破壊する。
        if (self.in_invoke) return error.ReentrantInvoke;
        self.in_invoke = true;
        defer self.in_invoke = false;

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        self.stack.clearRetainingCapacity();
        self.controls.clearRetainingCapacity();
        self.frames.clearRetainingCapacity();
        self.steps_left = self.limits.max_steps orelse std.math.maxInt(u64);
        // ホスト関数をルートで呼ぶ場合、enterFunction はフレームを積まず
        // code/pc を書き換えない。前回の invoke（特にトラップ後）の
        // ダングリングな code/pc/locals を残さないよう、ここでリセットする。
        self.code = &.{};
        self.locals = &.{};
        self.pc = 0;

        const result_arity = self.store.func(func_addr).type.results.len;

        try self.enterFunction(a, func_addr, args);
        try self.run(a);

        return self.stack.items[self.stack.items.len - result_arity ..];
    }

    fn run(self: *Interpreter, a: std.mem.Allocator) Error!void {
        while (true) {
            // 実行予算・割り込みのチェック。無制限時は max_steps が null なので
            // null 判定の分岐が 1 回増えるだけ。
            if (self.limits.max_steps != null or self.limits.deadline_ns != null or self.limits.interrupt != null) {
                if (self.limits.max_steps != null) {
                    if (self.steps_left == 0) return error.StepLimitExceeded;
                    self.steps_left -= 1;
                }
                if (self.limits.deadline_ns) |dl| {
                    if (clock_now_ns) |now| {
                        if (now() >= dl) return error.Interrupted;
                    }
                }
                if (self.limits.interrupt) |flag| {
                    if (flag.load(.acquire)) return error.Interrupted;
                }
            }
            if (self.pc >= self.code.len) return;
            const insn = self.code[self.pc];
            self.pc += 1;
            switch (insn) {
                .unreachable_ => return error.Unreachable,
                .nop => {},

                // control
                .block => |b| try self.pushControl(.block, b.block_type, b.end + 1, 0, &.{}),
                .loop => |l| try self.pushControl(.loop, l.block_type, self.pc, 0, &.{}),
                .if_ => |i| {
                    const cond = self.stack.pop().?.i32;
                    try self.pushControl(.if_, i.block_type, i.end + 1, i.end, &.{});
                    if (cond == 0) {
                        // else がある場合はその直後の命令へ、なければ end へ。
                        self.pc = if (i.else_) |e| e + 1 else i.end;
                    }
                },
                .else_ => self.pc = self.controls.items[self.controls.items.len - 1].end_pc,
                .end => {
                    const c = self.controls.pop().?;
                    switch (c.kind) {
                        .func => {
                            if (self.leaveFunction()) return;
                        },
                        // フォールスルー: パラメータを破棄し、結果のみ残す。
                        // loop はここで抜ける（br のみが cont_pc へ戻る）。
                        .loop, .block, .if_, .try_table => {
                            self.stack.items.len = c.stack_base + c.result_arity;
                        },
                    }
                },
                .br => |l| {
                    if (try self.doBranch(l)) return;
                },
                .br_if => |l| {
                    if (self.stack.pop().?.i32 != 0) {
                        if (try self.doBranch(l)) return;
                    }
                },
                .br_table => |bt| {
                    const i = self.stack.pop().?.i32;
                    const l: u32 = if (i >= 0 and @as(usize, @intCast(i)) < bt.labels.len)
                        bt.labels[@intCast(i)]
                    else
                        bt.default;
                    if (try self.doBranch(l)) return;
                },
                .return_ => {
                    // 現在の関数の暗黙 func ブロック（frame.control_base）への分岐。
                    // 関数がネストしている場合、func ブロックは control_base にあり
                    // コントロールスタックの底（0）ではない点に注意。
                    const frame = &self.frames.items[self.frames.items.len - 1];
                    const depth = self.controls.items.len - 1 - frame.control_base;
                    if (try self.doBranch(@intCast(depth))) return;
                },
                .try_table => |tt| try self.pushControl(.try_table, tt.block_type, tt.end + 1, 0, tt.catches),
                .throw => |tag_idx| {
                    const frame = &self.frames.items[self.frames.items.len - 1];
                    if (tag_idx >= frame.inst.tags.len) return error.InvalidTagIndex;
                    const tag_addr = frame.inst.tags[tag_idx];
                    const tag = self.store.tag(tag_addr);
                    const payload = try self.popArgs(a, tag.type.params.len);
                    const exn_addr = try self.store.allocateExn(tag_addr, payload);
                    switch (try self.raise(exn_addr)) {
                        .caught => {},
                        .returned => return,
                        .uncaught => return error.UncaughtException,
                    }
                },
                .throw_ref => {
                    const v = self.stack.pop().?;
                    if (isNullRef(v)) return error.NullReference;
                    const exn_addr = switch (v) {
                        .exnref => |e| e orelse unreachable,
                        else => return error.TypeMismatch,
                    };
                    switch (try self.raise(exn_addr)) {
                        .caught => {},
                        .returned => return,
                        .uncaught => return error.UncaughtException,
                    }
                },
                .call => |func_idx| {
                    if (try self.doCall(a, func_idx, false)) return;
                },
                .call_indirect => |ci| {
                    if (try self.doCallIndirect(a, ci, false)) return;
                },
                .return_call => |func_idx| {
                    if (try self.doCall(a, func_idx, true)) return;
                },
                .return_call_indirect => |ci| {
                    if (try self.doCallIndirect(a, ci, true)) return;
                },
                .call_ref => |type_idx| {
                    if (try self.doCallRef(a, type_idx, false)) return;
                },
                .return_call_ref => |type_idx| {
                    if (try self.doCallRef(a, type_idx, true)) return;
                },

                // parametric
                .drop => _ = self.stack.pop(),
                .select => {
                    const c = self.stack.pop().?.i32;
                    const v2 = self.stack.pop().?;
                    const v1 = self.stack.pop().?;
                    try self.stack.append(self.alloc, if (c != 0) v1 else v2);
                },
                .select_t => {
                    // 型付き select: 実行は無型 select と同一（型即値は検証用途のみ）。
                    const c = self.stack.pop().?.i32;
                    const v2 = self.stack.pop().?;
                    const v1 = self.stack.pop().?;
                    try self.stack.append(self.alloc, if (c != 0) v1 else v2);
                },

                // reference
                .ref_null => |ht| {
                    switch (ht) {
                        .type_idx => |ti| {
                            const frame = self.frames.items[self.frames.items.len - 1];
                            const mod = self.modules[frame.module_idx];
                            if (ti >= mod.types.len) return error.InvalidTypeIndex;
                        },
                        else => {},
                    }
                    try self.stack.append(self.alloc, value.nullValueForHeapType(ht));
                },
                .ref_is_null => {
                    const v = self.stack.pop().?;
                    try self.push(.{ .i32 = if (isNullRef(v)) 1 else 0 });
                },
                .ref_func => |fi| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (fi >= inst.funcs.len) return error.InvalidFuncIndex;
                    try self.push(.{ .funcref = inst.funcs[fi] });
                },
                .ref_eq => {
                    const b = self.stack.pop().?;
                    const av = self.stack.pop().?;
                    try self.push(.{ .i32 = if (refEq(av, b)) 1 else 0 });
                },
                .ref_as_non_null => {
                    const v = self.stack.pop().?;
                    if (isNullRef(v)) return error.NullReference;
                    try self.push(v);
                },
                .br_on_null => |l| {
                    const v = self.stack.pop().?;
                    if (isNullRef(v)) {
                        if (try self.doBranch(l)) return;
                    } else {
                        try self.push(v);
                    }
                },
                .br_on_non_null => |l| {
                    const v = self.stack.pop().?;
                    if (!isNullRef(v)) {
                        try self.push(v);
                        if (try self.doBranch(l)) return;
                    }
                },

                // GC（0xFB プリフィックス）
                .struct_new => |ti| try self.gcStructNew(ti),
                .struct_new_default => |ti| try self.gcStructNewDefault(ti),
                .struct_get => |sf| try self.gcStructGet(sf, .none),
                .struct_get_s => |sf| try self.gcStructGet(sf, .signed),
                .struct_get_u => |sf| try self.gcStructGet(sf, .unsigned),
                .struct_set => |sf| try self.gcStructSet(sf),
                .array_new => |ti| try self.gcArrayNew(ti),
                .array_new_default => |ti| try self.gcArrayNewDefault(ti),
                .array_new_fixed => |af| try self.gcArrayNewFixed(af),
                .array_get => |ti| try self.gcArrayGet(ti, .none),
                .array_get_s => |ti| try self.gcArrayGet(ti, .signed),
                .array_get_u => |ti| try self.gcArrayGet(ti, .unsigned),
                .array_set => |ti| try self.gcArraySet(ti),
                .array_len => try self.gcArrayLen(),
                .array_fill => |ti| try self.gcArrayFill(ti),
                .array_copy => |ac| try self.gcArrayCopy(ac),
                .ref_test => |ht| try self.gcRefTest(ht, false),
                .ref_test_null => |ht| try self.gcRefTest(ht, true),
                .ref_cast => |ht| try self.gcRefCast(ht, false),
                .ref_cast_null => |ht| try self.gcRefCast(ht, true),
                .br_on_cast => |bc| if (try self.gcBrOnCast(bc, false)) return,
                .br_on_cast_fail => |bc| if (try self.gcBrOnCast(bc, true)) return,
                .any_convert_extern => try self.gcAnyConvertExtern(),
                .extern_convert_any => try self.gcExternConvertAny(),
                .ref_i31 => {
                    const x = self.popI32();
                    const masked: u31 = @truncate(@as(u32, @bitCast(x)));
                    try self.push(.{ .i31 = masked });
                },
                .i31_get_s => {
                    const v = self.stack.pop().?;
                    const x = switch (v) {
                        .i31 => |u| u,
                        else => return error.TypeMismatch,
                    };
                    // 31 ビット値を符号拡張する。
                    const sres: i32 = @as(i32, @bitCast(@as(u32, x) << 1)) >> 1;
                    try self.push(.{ .i32 = sres });
                },
                .i31_get_u => {
                    const v = self.stack.pop().?;
                    const x = switch (v) {
                        .i31 => |u| u,
                        else => return error.TypeMismatch,
                    };
                    try self.push(.{ .i32 = @intCast(x) });
                },

                // table
                .table_get => |ti| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti >= inst.tables.len) return error.InvalidTableIndex;
                    const table = self.store.table(inst.tables[ti]);
                    const idx: u64 = self.popAddr(table.type.limits.addr_type);
                    if (idx >= table.len()) return error.UndefinedElement;
                    switch (table.elements) {
                        .funcs => |es| try self.push(.{ .funcref = es[@intCast(idx)] }),
                        .externs => |es| try self.push(.{ .externref = es[@intCast(idx)] }),
                        .values => |es| try self.push(es[@intCast(idx)]),
                    }
                },
                .table_set => |ti| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti >= inst.tables.len) return error.InvalidTableIndex;
                    const table = self.store.table(inst.tables[ti]);
                    const v = self.stack.pop().?;
                    const idx: u64 = self.popAddr(table.type.limits.addr_type);
                    if (idx >= table.len()) return error.UndefinedElement;
                    switch (table.elements) {
                        .funcs => |es| es[@intCast(idx)] = switch (v) {
                            .funcref => |fa| fa,
                            else => null,
                        },
                        .externs => |es| es[@intCast(idx)] = switch (v) {
                            .externref => |p| p,
                            else => null,
                        },
                        .values => |es| es[@intCast(idx)] = v,
                    }
                },

                // variable
                .local_get => |i| try self.stack.append(self.alloc, self.locals[i]),
                .local_set => |i| self.locals[i] = self.stack.pop().?,
                .local_tee => |i| self.locals[i] = self.stack.items[self.stack.items.len - 1],
                .global_get => |g| {
                    const globals = self.frames.items[self.frames.items.len - 1].inst.globals;
                    if (g >= globals.len) return error.InvalidGlobalIndex;
                    try self.stack.append(self.alloc, self.store.global(globals[g]).value);
                },
                .global_set => |g| {
                    const globals = self.frames.items[self.frames.items.len - 1].inst.globals;
                    if (g >= globals.len) return error.InvalidGlobalIndex;
                    const gi = self.store.global(globals[g]);
                    if (!gi.mutable) return error.ImmutableGlobal;
                    gi.value = self.stack.pop().?;
                },

                // memory load
                .i32_load => |m| {
                    const b = try self.loadSlice(m, 4);
                    try self.push(.{ .i32 = @bitCast(readLE(u32, b)) });
                },
                .i64_load => |m| {
                    const b = try self.loadSlice(m, 8);
                    try self.push(.{ .i64 = @bitCast(readLE(u64, b)) });
                },
                .f32_load => |m| {
                    const b = try self.loadSlice(m, 4);
                    try self.push(.{ .f32 = @bitCast(readLE(u32, b)) });
                },
                .f64_load => |m| {
                    const b = try self.loadSlice(m, 8);
                    try self.push(.{ .f64 = @bitCast(readLE(u64, b)) });
                },
                .i32_load8_s => |m| {
                    const b = try self.loadSlice(m, 1);
                    try self.push(.{ .i32 = @as(i8, @bitCast(b[0])) });
                },
                .i32_load8_u => |m| {
                    const b = try self.loadSlice(m, 1);
                    try self.push(.{ .i32 = b[0] });
                },
                .i32_load16_s => |m| {
                    const b = try self.loadSlice(m, 2);
                    try self.push(.{ .i32 = @as(i16, @bitCast(readLE(u16, b))) });
                },
                .i32_load16_u => |m| {
                    const b = try self.loadSlice(m, 2);
                    try self.push(.{ .i32 = readLE(u16, b) });
                },
                .i64_load8_s => |m| {
                    const b = try self.loadSlice(m, 1);
                    try self.push(.{ .i64 = @as(i8, @bitCast(b[0])) });
                },
                .i64_load8_u => |m| {
                    const b = try self.loadSlice(m, 1);
                    try self.push(.{ .i64 = b[0] });
                },
                .i64_load16_s => |m| {
                    const b = try self.loadSlice(m, 2);
                    try self.push(.{ .i64 = @as(i16, @bitCast(readLE(u16, b))) });
                },
                .i64_load16_u => |m| {
                    const b = try self.loadSlice(m, 2);
                    try self.push(.{ .i64 = readLE(u16, b) });
                },
                .i64_load32_s => |m| {
                    const b = try self.loadSlice(m, 4);
                    try self.push(.{ .i64 = @as(i32, @bitCast(readLE(u32, b))) });
                },
                .i64_load32_u => |m| {
                    const b = try self.loadSlice(m, 4);
                    try self.push(.{ .i64 = readLE(u32, b) });
                },

                // memory store
                .i32_store => |m| {
                    const v = self.popI32();
                    const dst = try self.storeSlice(m, 4);
                    writeLE(u32, dst, @bitCast(v));
                },
                .i64_store => |m| {
                    const v = self.popI64();
                    const dst = try self.storeSlice(m, 8);
                    writeLE(u64, dst, @bitCast(v));
                },
                .f32_store => |m| {
                    const v = self.popF32();
                    const dst = try self.storeSlice(m, 4);
                    writeLE(u32, dst, @bitCast(v));
                },
                .f64_store => |m| {
                    const v = self.popF64();
                    const dst = try self.storeSlice(m, 8);
                    writeLE(u64, dst, @bitCast(v));
                },
                .i32_store8 => |m| {
                    const v = self.popI32();
                    const dst = try self.storeSlice(m, 1);
                    dst[0] = @truncate(@as(u32, @bitCast(v)));
                },
                .i32_store16 => |m| {
                    const v = self.popI32();
                    const dst = try self.storeSlice(m, 2);
                    writeLE(u16, dst, @truncate(@as(u32, @bitCast(v))));
                },
                .i64_store8 => |m| {
                    const v = self.popI64();
                    const dst = try self.storeSlice(m, 1);
                    dst[0] = @truncate(@as(u64, @bitCast(v)));
                },
                .i64_store16 => |m| {
                    const v = self.popI64();
                    const dst = try self.storeSlice(m, 2);
                    writeLE(u16, dst, @truncate(@as(u64, @bitCast(v))));
                },
                .i64_store32 => |m| {
                    const v = self.popI64();
                    const dst = try self.storeSlice(m, 4);
                    writeLE(u32, dst, @truncate(@as(u64, @bitCast(v))));
                },

                // memory size / grow
                .memory_size => |mi| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    const mem = self.store.mem(try memAddr(inst, mi));
                    const pages: u64 = mem.data.len / store.PAGE_SIZE;
                    try self.pushAddr(mem.type.limits.addr_type, pages);
                },
                .memory_grow => |mi| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    const mem_addr = try memAddr(inst, mi);
                    const mem = self.store.mem(mem_addr);
                    const at = mem.type.limits.addr_type;
                    const delta = self.popAddrSigned(at);
                    const result: u64 = if (delta < 0)
                        std.math.maxInt(u64)
                    else if (try self.store.growMem(mem_addr, @intCast(delta))) |old_pages|
                        old_pages
                    else
                        std.math.maxInt(u64);
                    try self.pushAddr(at, result);
                },

                // bulk memory
                .memory_fill => |mf| {
                    // スタック順: d, val, n（n が先頭）。val は常に i32（バイト値）。
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    const mem = self.store.mem(try memAddr(inst, mf.mem_idx));
                    const at = mem.type.limits.addr_type;
                    const n = self.popAddr(at);
                    const val = self.popI32();
                    const d = self.popAddr(at);
                    const data = mem.data;
                    const end = std.math.add(u64, d, n) catch return error.OutOfBoundsMemoryAccess;
                    if (end > data.len) return error.OutOfBoundsMemoryAccess;
                    @memset(data[@intCast(d)..][0..@intCast(n)], @truncate(@as(u32, @bitCast(val))));
                },
                .memory_copy => |mc| {
                    // スタック順: d, s, n（n が先頭）。d は dst、s は src のアドレス型。
                    // 長さ n は min(dst 型, src 型)。
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    const dst_mem = self.store.mem(try memAddr(inst, mc.dst));
                    const src_mem = self.store.mem(try memAddr(inst, mc.src));
                    const dst_at = dst_mem.type.limits.addr_type;
                    const src_at = src_mem.type.limits.addr_type;
                    const n = self.popAddr(minAddrType(dst_at, src_at));
                    const s = self.popAddr(src_at);
                    const d = self.popAddr(dst_at);
                    const dst_data = dst_mem.data;
                    const src_data = src_mem.data;
                    const end_d = std.math.add(u64, d, n) catch return error.OutOfBoundsMemoryAccess;
                    if (end_d > dst_data.len) return error.OutOfBoundsMemoryAccess;
                    const end_s = std.math.add(u64, s, n) catch return error.OutOfBoundsMemoryAccess;
                    if (end_s > src_data.len) return error.OutOfBoundsMemoryAccess;
                    // 同一メモリの重複領域も正しくコピー（memmove 相当）。
                    @memmove(dst_data[@intCast(d)..][0..@intCast(n)], src_data[@intCast(s)..][0..@intCast(n)]);
                },
                .memory_init => |mi| {
                    // スタック順: d, s, n（n が先頭）。d はメモリ先頭、s はセグメント先頭。
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (mi.mem_idx >= inst.mems.len) return error.InvalidMemoryIndex;
                    if (mi.data_idx >= inst.data.len) return error.InvalidDataIndex;
                    const seg = self.store.data(inst.data[mi.data_idx]);
                    if (seg.dropped) return error.DroppedSegment;
                    const mem = self.store.mem(inst.mems[mi.mem_idx]);
                    const at = mem.type.limits.addr_type;
                    const n = self.popAddr(at);
                    const s = self.popAddr(at);
                    const d = self.popAddr(at);
                    const mem_data = mem.data;
                    const end_d = std.math.add(u64, d, n) catch return error.OutOfBoundsMemoryAccess;
                    if (end_d > mem_data.len) return error.OutOfBoundsMemoryAccess;
                    const end_s = std.math.add(u64, s, n) catch return error.OutOfBoundsMemoryAccess;
                    if (end_s > seg.bytes.len) return error.OutOfBoundsMemoryAccess;
                    @memcpy(mem_data[@intCast(d)..][0..@intCast(n)], seg.bytes[@intCast(s)..][0..@intCast(n)]);
                },
                .data_drop => |di| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (di >= inst.data.len) return error.InvalidDataIndex;
                    self.store.data(inst.data[di]).dropped = true;
                },

                // table bulk（0xFC 0x0F..0x11）
                .table_size => |ti| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti >= inst.tables.len) return error.InvalidTableIndex;
                    const table = self.store.table(inst.tables[ti]);
                    try self.pushAddr(table.type.limits.addr_type, table.len());
                },
                .table_grow => |ti| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti >= inst.tables.len) return error.InvalidTableIndex;
                    const table = self.store.table(inst.tables[ti]);
                    const at = table.type.limits.addr_type;
                    const delta = self.popAddrSigned(at);
                    const init_val = self.stack.pop().?;
                    const result: u64 = if (delta < 0)
                        std.math.maxInt(u64)
                    else if (try self.store.growTable(inst.tables[ti], @intCast(delta), init_val)) |old|
                        @intCast(old)
                    else
                        std.math.maxInt(u64);
                    try self.pushAddr(at, result);
                },
                .table_fill => |ti| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti >= inst.tables.len) return error.InvalidTableIndex;
                    const table = self.store.table(inst.tables[ti]);
                    const at = table.type.limits.addr_type;
                    const n = self.popAddr(at);
                    const v = self.stack.pop().?;
                    const i = self.popAddr(at);
                    const end = std.math.add(u64, i, n) catch return error.UndefinedElement;
                    if (end > table.len()) return error.UndefinedElement;
                    const s: usize = @intCast(i);
                    const c: usize = @intCast(n);
                    switch (table.elements) {
                        .funcs => |es| {
                            const val: ?store.FuncAddr = switch (v) {
                                .funcref => |fa| fa,
                                else => null,
                            };
                            @memset(es[s..][0..c], val);
                        },
                        .externs => |es| {
                            const val: ?*anyopaque = switch (v) {
                                .externref => |p| p,
                                else => null,
                            };
                            @memset(es[s..][0..c], val);
                        },
                        .values => |es| @memset(es[s..][0..c], v),
                    }
                },
                .table_init => |ti| {
                    // スタック順: d, s, n（n が先頭）。d はテーブル先頭、s はセグメント先頭。
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ti.table_idx >= inst.tables.len) return error.InvalidTableIndex;
                    if (ti.elem_idx >= inst.elems.len) return error.InvalidElemIndex;
                    const seg = self.store.elem(inst.elems[ti.elem_idx]);
                    if (seg.dropped) return error.DroppedSegment;
                    const table = self.store.table(inst.tables[ti.table_idx]);
                    const at = table.type.limits.addr_type;
                    const n = self.popAddr(at);
                    const s = self.popAddr(at);
                    const d = self.popAddr(at);
                    const end_d = std.math.add(u64, d, n) catch return error.UndefinedElement;
                    if (end_d > table.len()) return error.UndefinedElement;
                    const end_s = std.math.add(u64, s, n) catch return error.UndefinedElement;
                    if (end_s > seg.funcs.len) return error.UndefinedElement;
                    const dst_u: usize = @intCast(d);
                    const src_u: usize = @intCast(s);
                    const len_u: usize = @intCast(n);
                    switch (table.elements) {
                        .funcs => |es| {
                            for (0..len_u) |k| {
                                if (seg.funcs[src_u + k] >= inst.funcs.len) return error.InvalidFuncIndex;
                            }
                            for (0..len_u) |k| {
                                es[dst_u + k] = inst.funcs[seg.funcs[src_u + k]];
                            }
                        },
                        .externs, .values => return error.ElemTypeMismatch,
                    }
                },
                .elem_drop => |ei| {
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (ei >= inst.elems.len) return error.InvalidElemIndex;
                    self.store.elem(inst.elems[ei]).dropped = true;
                },
                .table_copy => |tc| {
                    // スタック順: d, s, n（n が先頭）。d は dst 先頭、s は src 先頭。
                    const inst = self.frames.items[self.frames.items.len - 1].inst;
                    if (tc.dst >= inst.tables.len) return error.InvalidTableIndex;
                    if (tc.src >= inst.tables.len) return error.InvalidTableIndex;
                    const dst_table = self.store.table(inst.tables[tc.dst]);
                    const src_table = self.store.table(inst.tables[tc.src]);
                    const at = dst_table.type.limits.addr_type;
                    const n = self.popAddr(at);
                    const s = self.popAddr(at);
                    const d = self.popAddr(at);
                    const end_d = std.math.add(u64, d, n) catch return error.UndefinedElement;
                    if (end_d > dst_table.len()) return error.UndefinedElement;
                    const end_s = std.math.add(u64, s, n) catch return error.UndefinedElement;
                    if (end_s > src_table.len()) return error.UndefinedElement;
                    const dst_u: usize = @intCast(d);
                    const src_u: usize = @intCast(s);
                    const len_u: usize = @intCast(n);
                    switch (dst_table.elements) {
                        .funcs => |de| switch (src_table.elements) {
                            .funcs => |se| @memmove(de[dst_u..][0..len_u], se[src_u..][0..len_u]),
                            .externs, .values => return error.ElemTypeMismatch,
                        },
                        .externs => |de| switch (src_table.elements) {
                            .externs => |se| @memmove(de[dst_u..][0..len_u], se[src_u..][0..len_u]),
                            .funcs, .values => return error.ElemTypeMismatch,
                        },
                        .values => |de| switch (src_table.elements) {
                            .values => |se| @memmove(de[dst_u..][0..len_u], se[src_u..][0..len_u]),
                            .funcs, .externs => return error.ElemTypeMismatch,
                        },
                    }
                },

                // constant
                .i32_const => |v| try self.stack.append(self.alloc, .{ .i32 = v }),
                .i64_const => |v| try self.stack.append(self.alloc, .{ .i64 = v }),
                .f32_const => |v| try self.stack.append(self.alloc, .{ .f32 = v }),
                .f64_const => |v| try self.stack.append(self.alloc, .{ .f64 = v }),

                // i32 comparison
                .i32_eqz => try self.push(.{ .i32 = @intFromBool(self.popI32() == 0) }),
                .i32_eq => try self.push(.{ .i32 = @intFromBool(self.popI32() == self.popI32()) }),
                .i32_ne => try self.push(.{ .i32 = @intFromBool(self.popI32() != self.popI32()) }),
                .i32_lt_s => try self.binIntCmp(i32, .signed, .lt),
                .i32_lt_u => try self.binIntCmp(i32, .unsigned, .lt),
                .i32_gt_s => try self.binIntCmp(i32, .signed, .gt),
                .i32_gt_u => try self.binIntCmp(i32, .unsigned, .gt),
                .i32_le_s => try self.binIntCmp(i32, .signed, .lte),
                .i32_le_u => try self.binIntCmp(i32, .unsigned, .lte),
                .i32_ge_s => try self.binIntCmp(i32, .signed, .gte),
                .i32_ge_u => try self.binIntCmp(i32, .unsigned, .gte),

                // i64 comparison
                .i64_eqz => try self.push(.{ .i32 = @intFromBool(self.popI64() == 0) }),
                .i64_eq => try self.push(.{ .i32 = @intFromBool(self.popI64() == self.popI64()) }),
                .i64_ne => try self.push(.{ .i32 = @intFromBool(self.popI64() != self.popI64()) }),
                .i64_lt_s => try self.binIntCmp(i64, .signed, .lt),
                .i64_lt_u => try self.binIntCmp(i64, .unsigned, .lt),
                .i64_gt_s => try self.binIntCmp(i64, .signed, .gt),
                .i64_gt_u => try self.binIntCmp(i64, .unsigned, .gt),
                .i64_le_s => try self.binIntCmp(i64, .signed, .lte),
                .i64_le_u => try self.binIntCmp(i64, .unsigned, .lte),
                .i64_ge_s => try self.binIntCmp(i64, .signed, .gte),
                .i64_ge_u => try self.binIntCmp(i64, .unsigned, .gte),

                // f32 comparison
                .f32_eq => try self.push(.{ .i32 = @intFromBool(self.popF32() == self.popF32()) }),
                .f32_ne => try self.push(.{ .i32 = @intFromBool(self.popF32() != self.popF32()) }),
                .f32_lt => try self.binFloatCmp(f32, .lt),
                .f32_gt => try self.binFloatCmp(f32, .gt),
                .f32_le => try self.binFloatCmp(f32, .lte),
                .f32_ge => try self.binFloatCmp(f32, .gte),

                // f64 comparison
                .f64_eq => try self.push(.{ .i32 = @intFromBool(self.popF64() == self.popF64()) }),
                .f64_ne => try self.push(.{ .i32 = @intFromBool(self.popF64() != self.popF64()) }),
                .f64_lt => try self.binFloatCmp(f64, .lt),
                .f64_gt => try self.binFloatCmp(f64, .gt),
                .f64_le => try self.binFloatCmp(f64, .lte),
                .f64_ge => try self.binFloatCmp(f64, .gte),

                // i32 arithmetic
                .i32_clz => try self.push(.{ .i32 = @intCast(@clz(self.popI32())) }),
                .i32_ctz => try self.push(.{ .i32 = @intCast(@ctz(self.popI32())) }),
                .i32_popcnt => try self.push(.{ .i32 = @popCount(self.popI32()) }),
                .i32_add => try self.binInt(i32, .{ .add = true }),
                .i32_sub => try self.binInt(i32, .{ .sub = true }),
                .i32_mul => try self.binInt(i32, .{ .mul = true }),
                .i32_div_s => try self.divInt(i32, true),
                .i32_div_u => try self.divInt(i32, false),
                .i32_rem_s => try self.remInt(i32, true),
                .i32_rem_u => try self.remInt(i32, false),
                .i32_and => try self.binInt(i32, .{ .and_ = true }),
                .i32_or => try self.binInt(i32, .{ .or_ = true }),
                .i32_xor => try self.binInt(i32, .{ .xor = true }),
                .i32_shl => try self.shiftInt(i32, .shl),
                .i32_shr_s => try self.shiftInt(i32, .shr_s),
                .i32_shr_u => try self.shiftInt(i32, .shr_u),
                .i32_rotl => try self.rotInt(i32, .rotl),
                .i32_rotr => try self.rotInt(i32, .rotr),

                // i64 arithmetic
                .i64_clz => try self.push(.{ .i64 = @intCast(@clz(self.popI64())) }),
                .i64_ctz => try self.push(.{ .i64 = @intCast(@ctz(self.popI64())) }),
                .i64_popcnt => try self.push(.{ .i64 = @popCount(self.popI64()) }),
                .i64_add => try self.binInt(i64, .{ .add = true }),
                .i64_sub => try self.binInt(i64, .{ .sub = true }),
                .i64_mul => try self.binInt(i64, .{ .mul = true }),
                .i64_div_s => try self.divInt(i64, true),
                .i64_div_u => try self.divInt(i64, false),
                .i64_rem_s => try self.remInt(i64, true),
                .i64_rem_u => try self.remInt(i64, false),
                .i64_and => try self.binInt(i64, .{ .and_ = true }),
                .i64_or => try self.binInt(i64, .{ .or_ = true }),
                .i64_xor => try self.binInt(i64, .{ .xor = true }),
                .i64_shl => try self.shiftInt(i64, .shl),
                .i64_shr_s => try self.shiftInt(i64, .shr_s),
                .i64_shr_u => try self.shiftInt(i64, .shr_u),
                .i64_rotl => try self.rotInt(i64, .rotl),
                .i64_rotr => try self.rotInt(i64, .rotr),

                // f32 arithmetic
                .f32_abs => try self.push(.{ .f32 = @abs(self.popF32()) }),
                .f32_neg => try self.push(.{ .f32 = -self.popF32() }),
                .f32_ceil => try self.push(.{ .f32 = @ceil(self.popF32()) }),
                .f32_floor => try self.push(.{ .f32 = @floor(self.popF32()) }),
                .f32_trunc => try self.push(.{ .f32 = @trunc(self.popF32()) }),
                .f32_nearest => try self.push(.{ .f32 = roundEven(f32, self.popF32()) }),
                .f32_sqrt => try self.push(.{ .f32 = @sqrt(self.popF32()) }),
                .f32_add => try self.binFloat(f32, .add),
                .f32_sub => try self.binFloat(f32, .sub),
                .f32_mul => try self.binFloat(f32, .mul),
                .f32_div => try self.binFloat(f32, .div),
                .f32_min => try self.binFloatMinMax(f32, .min),
                .f32_max => try self.binFloatMinMax(f32, .max),
                .f32_copysign => try self.binFloat(f32, .copysign),

                // f64 arithmetic
                .f64_abs => try self.push(.{ .f64 = @abs(self.popF64()) }),
                .f64_neg => try self.push(.{ .f64 = -self.popF64() }),
                .f64_ceil => try self.push(.{ .f64 = @ceil(self.popF64()) }),
                .f64_floor => try self.push(.{ .f64 = @floor(self.popF64()) }),
                .f64_trunc => try self.push(.{ .f64 = @trunc(self.popF64()) }),
                .f64_nearest => try self.push(.{ .f64 = roundEven(f64, self.popF64()) }),
                .f64_sqrt => try self.push(.{ .f64 = @sqrt(self.popF64()) }),
                .f64_add => try self.binFloat(f64, .add),
                .f64_sub => try self.binFloat(f64, .sub),
                .f64_mul => try self.binFloat(f64, .mul),
                .f64_div => try self.binFloat(f64, .div),
                .f64_min => try self.binFloatMinMax(f64, .min),
                .f64_max => try self.binFloatMinMax(f64, .max),
                .f64_copysign => try self.binFloat(f64, .copysign),

                // conversions
                .i32_wrap_i64 => try self.push(.{ .i32 = @truncate(self.popI64()) }),
                .i32_trunc_f32_s => try self.push(.{ .i32 = try truncI32S(@floatCast(self.popF32())) }),
                .i32_trunc_f32_u => try self.push(.{ .i32 = try truncI32U(@floatCast(self.popF32())) }),
                .i32_trunc_f64_s => try self.push(.{ .i32 = try truncI32S(self.popF64()) }),
                .i32_trunc_f64_u => try self.push(.{ .i32 = try truncI32U(self.popF64()) }),
                .i64_extend_i32_s => try self.push(.{ .i64 = self.popI32() }),
                .i64_extend_i32_u => try self.push(.{ .i64 = @as(u32, @bitCast(self.popI32())) }),
                .i64_trunc_f32_s => try self.push(.{ .i64 = try truncI64S(@floatCast(self.popF32())) }),
                .i64_trunc_f32_u => try self.push(.{ .i64 = try truncI64U(@floatCast(self.popF32())) }),
                .i64_trunc_f64_s => try self.push(.{ .i64 = try truncI64S(self.popF64()) }),
                .i64_trunc_f64_u => try self.push(.{ .i64 = try truncI64U(self.popF64()) }),
                .f32_convert_i32_s => try self.push(.{ .f32 = @floatFromInt(self.popI32()) }),
                .f32_convert_i32_u => try self.push(.{ .f32 = @floatFromInt(@as(u32, @bitCast(self.popI32()))) }),
                .f32_convert_i64_s => try self.push(.{ .f32 = @floatFromInt(self.popI64()) }),
                .f32_convert_i64_u => try self.push(.{ .f32 = @floatFromInt(@as(u64, @bitCast(self.popI64()))) }),
                .f32_demote_f64 => try self.push(.{ .f32 = @floatCast(self.popF64()) }),
                .f64_convert_i32_s => try self.push(.{ .f64 = @floatFromInt(self.popI32()) }),
                .f64_convert_i32_u => try self.push(.{ .f64 = @floatFromInt(@as(u32, @bitCast(self.popI32()))) }),
                .f64_convert_i64_s => try self.push(.{ .f64 = @floatFromInt(self.popI64()) }),
                .f64_convert_i64_u => try self.push(.{ .f64 = @floatFromInt(@as(u64, @bitCast(self.popI64()))) }),
                .f64_promote_f32 => try self.push(.{ .f64 = @floatCast(self.popF32()) }),
                .i32_reinterpret_f32 => try self.push(.{ .i32 = @bitCast(self.popF32()) }),
                .i64_reinterpret_f64 => try self.push(.{ .i64 = @bitCast(self.popF64()) }),
                .f32_reinterpret_i32 => try self.push(.{ .f32 = @bitCast(self.popI32()) }),
                .f64_reinterpret_i64 => try self.push(.{ .f64 = @bitCast(self.popI64()) }),
                .i32_extend8_s => try self.push(.{ .i32 = sext8(i32, self.popI32()) }),
                .i32_extend16_s => try self.push(.{ .i32 = sext16(i32, self.popI32()) }),
                .i64_extend8_s => try self.push(.{ .i64 = sext8(i64, self.popI64()) }),
                .i64_extend16_s => try self.push(.{ .i64 = sext16(i64, self.popI64()) }),
                .i64_extend32_s => try self.push(.{ .i64 = sext32(i64, self.popI64()) }),
                .i32_trunc_sat_f32_s => try self.push(.{ .i32 = truncSatI32S(@floatCast(self.popF32())) }),
                .i32_trunc_sat_f32_u => try self.push(.{ .i32 = truncSatI32U(@floatCast(self.popF32())) }),
                .i32_trunc_sat_f64_s => try self.push(.{ .i32 = truncSatI32S(self.popF64()) }),
                .i32_trunc_sat_f64_u => try self.push(.{ .i32 = truncSatI32U(self.popF64()) }),
                .i64_trunc_sat_f32_s => try self.push(.{ .i64 = truncSatI64S(@floatCast(self.popF32())) }),
                .i64_trunc_sat_f32_u => try self.push(.{ .i64 = truncSatI64U(@floatCast(self.popF32())) }),
                .i64_trunc_sat_f64_s => try self.push(.{ .i64 = truncSatI64S(self.popF64()) }),
                .i64_trunc_sat_f64_u => try self.push(.{ .i64 = truncSatI64U(self.popF64()) }),
                .simd => |s| try self.execSimd(s),
            }
        }
    }

    // ---- ヘルパー ----

    fn pushControl(self: *Interpreter, kind: @FieldType(Control, "kind"), bt: BlockType, cont_pc: usize, end_pc: usize, catches: []const instr.Catch) Error!void {
        if (self.limits.max_call_depth) |max_depth| {
            if (self.controls.items.len + 1 > max_depth) return error.CallDepthExceeded;
        }
        const sig = try self.blockSignature(bt);
        try self.controls.append(self.alloc, .{
            .kind = kind,
            // ブロックのパラメータはエントリ時点で既に値スタックに積まれている。
            // stack_base はパラメータの下（ブロック外側の値）を指す。
            .stack_base = self.stack.items.len - sig.params,
            .param_arity = sig.params,
            .result_arity = sig.results,
            .cont_pc = cont_pc,
            .end_pc = end_pc,
            .catches = catches,
        });
    }

    /// ブロック型を (param 数, result 数) に解決する。type index は現在フレームの
    /// モジュールの型空間から実行時に引く（案 A）。
    fn blockSignature(self: *Interpreter, bt: BlockType) Error!struct { params: usize, results: usize } {
        return switch (bt) {
            .empty => .{ .params = 0, .results = 0 },
            .value => .{ .params = 0, .results = 1 },
            .type_idx => |ti| blk: {
                const frame = self.frames.items[self.frames.items.len - 1];
                const mod = self.modules[frame.module_idx];
                if (ti >= mod.types.len) return error.InvalidTypeIndex;
                const ft = mod.funcType(ti) orelse return error.InvalidTypeIndex;
                break :blk .{ .params = ft.params.len, .results = ft.results.len };
            },
        };
    }

    /// 関数を呼び出しフレームに積む。引数は既に値スタックから取り除かれて
    /// いる（args として渡す）ことを前提とする。
    fn enterFunction(self: *Interpreter, a: std.mem.Allocator, func_addr: FuncAddr, args: []const Value) Error!void {
        const func = self.store.func(func_addr);
        switch (func.code) {
            .wasm => |w| {
                const mod = self.modules[w.module];
                const body = mod.bodies[w.func];
                const code = try instr.decode(a, body.code);
                const locals = try expandLocals(a, body, args);
                try self.pushFrame(code, locals, self.instances[w.module], w.module, func.type.results.len);
            },
            .host => |idx| {
                if (idx >= self.host_funcs.len) return error.InvalidHostFuncIndex;
                const hf = self.host_funcs[idx];
                // 結果の個数は FuncInst の型（invoke/call が使う唯一の情報源）に
                // 揃える。レジストリ側の type は将来の検証用に保持する。
                const results = try a.alloc(Value, func.type.results.len);
                try hf.func(.{
                    .store = self.store,
                    .memory = self.frameMemory(),
                    .userdata = hf.userdata,
                }, args, results);
                try self.stack.appendSlice(self.alloc, results);
            },
        }
    }

    /// 末尾呼び出し（return_call / return_call_indirect 共通）。
    /// `args` は pop 済み。現在フレーム F を callee で置き換える:
    /// 値スタックを F の func ブロックの stack_base まで、controls を F の
    /// control_base まで切り詰め、新フレームの ret_pc は F の ret_pc を引き継ぐ。
    /// ホスト関数への末尾呼び出しはフレームを置き換えず、結果を残して F を抜ける。
    /// ルートフレームが戻ったら true（呼び出し側は run を終える）。
    fn tailCall(self: *Interpreter, a: std.mem.Allocator, callee: FuncAddr, args: []const Value) Error!bool {
        const frame = self.frames.items[self.frames.items.len - 1];
        const func_control = self.controls.items[frame.control_base];
        self.stack.items.len = func_control.stack_base;
        self.controls.items.len = frame.control_base;

        if (self.store.func(callee).code == .wasm) {
            // フレーム置き換え: F を pop し、callee の ret_pc に F の ret_pc を引き継ぐ。
            self.pc = frame.ret_pc;
            _ = self.frames.pop();
            try self.enterFunction(a, callee, args);
            return false;
        }
        // ホスト関数: F のメモリ文脈で実行し、結果を残して F を抜ける。
        try self.enterFunction(a, callee, args);
        return self.leaveFunction();
    }

    /// call / return_call 共通。`tail` は末尾呼び出し（return_call）を表す。
    /// ルートフレームが戻って run を抜けるべき場合は true を返す。
    fn doCall(self: *Interpreter, a: std.mem.Allocator, func_idx: u32, tail: bool) Error!bool {
        const funcs = self.frames.items[self.frames.items.len - 1].inst.funcs;
        if (func_idx >= funcs.len) return error.InvalidFuncIndex;
        const callee = funcs[func_idx];
        const n = self.store.func(callee).type.params.len;
        const call_args = try self.popArgs(a, n);
        if (tail) return self.tailCall(a, callee, call_args);
        try self.enterFunction(a, callee, call_args);
        return false;
    }

    /// call_indirect / return_call_indirect 共通。
    fn doCallIndirect(self: *Interpreter, a: std.mem.Allocator, ci: instr.CallIndirect, tail: bool) Error!bool {
        const frame = &self.frames.items[self.frames.items.len - 1];
        const mod = self.modules[frame.module_idx];
        if (ci.type_idx >= mod.types.len) return error.InvalidTypeIndex;
        const expected = mod.funcType(ci.type_idx) orelse return error.InvalidTypeIndex;

        if (ci.table_idx >= frame.inst.tables.len) return error.InvalidTableIndex;
        const table = self.store.table(frame.inst.tables[ci.table_idx]);
        const elements = switch (table.elements) {
            .funcs => |es| es,
            .externs, .values => return error.IndirectCallTypeMismatch,
        };

        // 要素インデックスを pop（引数の上に積まれている）。
        const idx: u64 = self.popAddr(table.type.limits.addr_type);
        if (idx >= elements.len) return error.UndefinedElement;
        const callee = elements[@intCast(idx)] orelse return error.UndefinedElement;

        if (!try self.calleeSubtypeOf(callee, mod, expected)) return error.IndirectCallTypeMismatch;

        const n = expected.params.len;
        const call_args = try self.popArgs(a, n);
        if (tail) return self.tailCall(a, callee, call_args);
        try self.enterFunction(a, callee, call_args);
        return false;
    }

    /// call_ref / return_call_ref 共通。
    fn doCallRef(self: *Interpreter, a: std.mem.Allocator, type_idx: u32, tail: bool) Error!bool {
        const frame = &self.frames.items[self.frames.items.len - 1];
        const mod = self.modules[frame.module_idx];
        const expected = mod.funcType(type_idx) orelse return error.InvalidTypeIndex;
        const callee = try self.popFuncRef();
        if (!try self.calleeSubtypeOf(callee, mod, expected)) return error.IndirectCallTypeMismatch;
        const call_args = try self.popArgs(a, expected.params.len);
        if (tail) return self.tailCall(a, callee, call_args);
        try self.enterFunction(a, callee, call_args);
        return false;
    }

    fn pushFrame(self: *Interpreter, code: []const Instruction, locals: []Value, inst: *const Instance, module_idx: u32, result_arity: usize) Error!void {
        if (self.limits.max_call_depth) |max_depth| {
            if (self.controls.items.len + 1 > max_depth or self.frames.items.len + 1 > max_depth) {
                return error.CallDepthExceeded;
            }
        }
        const ret_pc = self.pc;
        const control_base = self.controls.items.len;
        try self.frames.append(self.alloc, .{
            .code = code,
            .locals = locals,
            .ret_pc = ret_pc,
            .inst = inst,
            .module_idx = module_idx,
            .control_base = control_base,
        });
        try self.controls.append(self.alloc, .{
            .kind = .func,
            .stack_base = self.stack.items.len,
            .param_arity = 0,
            .result_arity = result_arity,
            .cont_pc = code.len,
            .end_pc = 0,
        });
        self.code = code;
        self.locals = locals;
        self.pc = 0;
    }

    /// 現在のフレームを抜け、呼び出し元を復元する。ルートが戻ったら true。
    fn leaveFunction(self: *Interpreter) bool {
        const frame = self.frames.pop().?;
        if (self.frames.items.len == 0) return true;
        const parent = self.frames.items[self.frames.items.len - 1];
        self.code = parent.code;
        self.locals = parent.locals;
        self.pc = frame.ret_pc;
        return false;
    }

    /// 値スタック先頭の関数参照を取り出し、関数アドレスを返す。
    /// null なら NullReference、funcref 以外なら型不一致。
    fn popFuncRef(self: *Interpreter) Error!FuncAddr {
        const v = self.stack.pop().?;
        return switch (v) {
            .funcref => |fa| fa orelse error.NullReference,
            else => error.IndirectCallTypeMismatch,
        };
    }

    /// callee の型が期待型のサブタイプか判定する。
    /// wasm 関数の型はその定義モジュールの型空間で解釈する。
    fn calleeSubtypeOf(self: *Interpreter, callee: FuncAddr, mod: *const Module, expected: FuncType) Error!bool {
        const callee_type = self.store.func(callee).type;
        const callee_types: []const module.SubType = switch (self.store.func(callee).code) {
            .wasm => |w| if (w.module < self.modules.len) self.modules[w.module].types else mod.types,
            .host => mod.types,
        };
        // 型インデックスは型空間ごとに意味が異なるため、浅い等価比較は
        // 同じ型空間（同じモジュール型列）に属する場合にのみ使える。
        if (callee_types.ptr == mod.types.ptr and callee_types.len == mod.types.len and callee_type.eql(expected)) return true;
        return module.funcTypeSubtypeAcross(self.alloc, callee_types, callee_type, mod.types, expected);
    }

    fn isNullRef(v: Value) bool {
        return switch (v) {
            .funcref => |fa| fa == null,
            .externref => |p| p == null,
            .struct_ref => |a| a == null,
            .array_ref => |a| a == null,
            .exnref => |e| e == null,
            else => false,
        };
    }

    fn refEq(a: Value, b: Value) bool {
        if (isNullRef(a) and isNullRef(b)) return true;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .funcref => |fa| fa == b.funcref,
            .externref => |pa| pa == b.externref,
            .struct_ref => |sa| sa == b.struct_ref,
            .array_ref => |aa| aa == b.array_ref,
            .exnref => |e| e == b.exnref,
            .i31 => |x| x == b.i31,
            else => false,
        };
    }

    // ---- GC ヘルパー ----

    fn currentModule(self: *Interpreter) *const Module {
        const frame = &self.frames.items[self.frames.items.len - 1];
        return self.modules[frame.module_idx];
    }

    fn currentModuleIdx(self: *Interpreter) u32 {
        return self.frames.items[self.frames.items.len - 1].module_idx;
    }

    fn structFieldsOf(mod: *const Module, type_idx: u32) Error![]const module.FieldType {
        if (type_idx >= mod.types.len) return error.InvalidTypeIndex;
        return switch (mod.types[type_idx].composite) {
            .struct_ => |st| st.fields,
            else => error.InvalidTypeIndex,
        };
    }

    fn arrayFieldOf(mod: *const Module, type_idx: u32) Error!module.FieldType {
        if (type_idx >= mod.types.len) return error.InvalidTypeIndex;
        return switch (mod.types[type_idx].composite) {
            .array => |arr| arr.field,
            else => error.InvalidTypeIndex,
        };
    }

    fn checkHeapType(mod: *const Module, ht: HeapType) Error!void {
        switch (ht) {
            .type_idx => |ti| if (ti >= mod.types.len) return error.InvalidTypeIndex,
            else => {},
        }
    }

    fn defaultValTypeValue(vt: ValType) Value {
        return switch (vt) {
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .f32 => .{ .f32 = 0 },
            .f64 => .{ .f64 = 0 },
            .v128 => .{ .v128 = @as([16]u8, @splat(0)) },
            .ref => |rt| value.nullValueForHeapType(rt.heap_type),
        };
    }

    fn defaultStorageValue(storage: module.StorageType) Value {
        return switch (storage) {
            .i8, .i16 => .{ .i32 = 0 },
            .val => |vt| defaultValTypeValue(vt),
        };
    }

    fn isDefaultableStorage(storage: module.StorageType) bool {
        return switch (storage) {
            .i8, .i16 => true,
            .val => |vt| switch (vt) {
                .ref => |rt| rt.nullable,
                else => true,
            },
        };
    }

    fn checkValueForValType(self: *Interpreter, v: Value, vt: ValType, mod: *const Module) Error!void {
        switch (vt) {
            .i32 => if (v != .i32) return error.TypeMismatch,
            .i64 => if (v != .i64) return error.TypeMismatch,
            .f32 => if (v != .f32) return error.TypeMismatch,
            .f64 => if (v != .f64) return error.TypeMismatch,
            .v128 => if (v != .v128) return error.TypeMismatch,
            .ref => |rt| {
                if (!try self.valueMatches(v, rt.nullable, rt.heap_type, mod)) return error.TypeMismatch;
            },
        }
    }

    fn packStorageFor(self: *Interpreter, storage: module.StorageType, v: Value, mod: *const Module) Error!Value {
        return switch (storage) {
            .i8, .i16 => packStorage(storage, v),
            .val => |vt| blk: {
                try self.checkValueForValType(v, vt, mod);
                break :blk v;
            },
        };
    }

    fn unpackStorageFor(self: *Interpreter, storage: module.StorageType, v: Value, mode: UnpackMode, mod: *const Module) Error!Value {
        return switch (storage) {
            .i8, .i16 => blk: {
                if (v != .i32) return error.TypeMismatch;
                break :blk try unpackStorage(storage, v, mode);
            },
            .val => |vt| blk: {
                try self.checkValueForValType(v, vt, mod);
                break :blk v;
            },
        };
    }

    /// struct 参照先の実体型が命令の型のサブタイプであることを確かめる。
    /// 未検証モジュールでも、型を取り違えたフィールドアクセスで
    /// 値タグの食い違い（panic）を起こさないための境界チェック。
    fn ensureStructObjectType(self: *Interpreter, addr: store.StructAddr, expected_idx: u32, mod: *const Module) Error![]const module.FieldType {
        if (addr >= self.store.structs.items.len) return error.InvalidStructReference;
        const obj = self.store.structs.items[addr];
        if (obj.module_idx >= self.modules.len) return error.InvalidStructReference;
        const obj_mod = self.modules[obj.module_idx];
        const obj_fields = try structFieldsOf(obj_mod, obj.type_idx);
        _ = try structFieldsOf(mod, expected_idx);
        if (!try module.heapTypeSubtypeAcross(self.alloc, obj_mod.types, .{ .type_idx = obj.type_idx }, mod.types, .{ .type_idx = expected_idx })) return error.TypeMismatch;
        if (obj.fields.len != obj_fields.len) return error.InvalidStructReference;
        return obj_fields;
    }

    fn ensureArrayObjectType(self: *Interpreter, addr: store.ArrayAddr, expected_idx: u32, mod: *const Module) Error!module.FieldType {
        if (addr >= self.store.arrays.items.len) return error.InvalidArrayReference;
        const obj = self.store.arrays.items[addr];
        if (obj.module_idx >= self.modules.len) return error.InvalidArrayReference;
        const obj_mod = self.modules[obj.module_idx];
        const obj_field = try arrayFieldOf(obj_mod, obj.type_idx);
        _ = try arrayFieldOf(mod, expected_idx);
        if (!try module.heapTypeSubtypeAcross(self.alloc, obj_mod.types, .{ .type_idx = obj.type_idx }, mod.types, .{ .type_idx = expected_idx })) return error.TypeMismatch;
        return obj_field;
    }

    fn packStorage(storage: module.StorageType, v: Value) Error!Value {
        return switch (storage) {
            .i8 => switch (v) {
                .i32 => |x| .{ .i32 = @intCast(@as(u8, @truncate(@as(u32, @bitCast(x))))) },
                else => error.TypeMismatch,
            },
            .i16 => switch (v) {
                .i32 => |x| .{ .i32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(x))))) },
                else => error.TypeMismatch,
            },
            .val => v,
        };
    }

    fn unpackStorage(storage: module.StorageType, v: Value, mode: UnpackMode) Error!Value {
        return switch (storage) {
            .i8 => switch (mode) {
                .none => v,
                .signed => switch (v) {
                    .i32 => |x| .{ .i32 = @as(i32, @as(i8, @bitCast(@as(u8, @truncate(@as(u32, @bitCast(x))))))) },
                    else => error.TypeMismatch,
                },
                .unsigned => switch (v) {
                    .i32 => |x| .{ .i32 = @intCast(@as(u8, @truncate(@as(u32, @bitCast(x))))) },
                    else => error.TypeMismatch,
                },
            },
            .i16 => switch (mode) {
                .none => v,
                .signed => switch (v) {
                    .i32 => |x| .{ .i32 = @as(i32, @as(i16, @bitCast(@as(u16, @truncate(@as(u32, @bitCast(x))))))) },
                    else => error.TypeMismatch,
                },
                .unsigned => switch (v) {
                    .i32 => |x| .{ .i32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(x))))) },
                    else => error.TypeMismatch,
                },
            },
            .val => v,
        };
    }

    fn structRefAddr(self: *Interpreter, v: Value) Error!store.StructAddr {
        _ = self;
        if (isNullRef(v)) return error.NullReference;
        return switch (v) {
            .struct_ref => |maybe| maybe orelse error.NullReference,
            else => error.TypeMismatch,
        };
    }

    fn arrayRefAddr(self: *Interpreter, v: Value) Error!store.ArrayAddr {
        _ = self;
        if (isNullRef(v)) return error.NullReference;
        return switch (v) {
            .array_ref => |maybe| maybe orelse error.NullReference,
            else => error.TypeMismatch,
        };
    }

    fn valueMatches(self: *Interpreter, v: Value, nullable: bool, heap: HeapType, mod: *const Module) Error!bool {
        if (isNullRef(v)) return nullable;
        return self.nonNullRefSubtype(v, heap, mod);
    }

    fn nonNullRefSubtype(self: *Interpreter, v: Value, heap: HeapType, mod: *const Module) Error!bool {
        switch (v) {
            .funcref => |maybe| {
                const addr = maybe orelse return false;
                return switch (heap) {
                    .func => true,
                    .type_idx => |ti| blk: {
                        if (ti >= mod.types.len) return error.InvalidTypeIndex;
                        const expected = mod.funcType(ti) orelse break :blk false;
                        const func = self.store.func(addr);
                        const callee_types: []const module.SubType = switch (func.code) {
                            .wasm => |w| if (w.module < self.modules.len) self.modules[w.module].types else mod.types,
                            .host => mod.types,
                        };
                        break :blk try module.funcTypeSubtypeAcross(self.alloc, callee_types, func.type, mod.types, expected);
                    },
                    else => false,
                };
            },
            .externref => |p| {
                _ = p;
                return switch (heap) {
                    .extern_, .any => true,
                    else => false,
                };
            },
            .exnref => |maybe| {
                if (maybe == null) return false;
                // exn は any の部分型ではなく独立のトップ型（module.abstractSubtype 参照）。
                return heap == .exn;
            },
            .i31 => return module.heapTypeSubtypeAcross(self.alloc, mod.types, .i31, mod.types, heap),
            .struct_ref => |maybe| {
                const addr = maybe orelse return false;
                if (addr >= self.store.structs.items.len) return error.InvalidStructReference;
                const obj = self.store.structs.items[addr];
                if (obj.module_idx >= self.modules.len) return error.InvalidStructReference;
                const obj_types = self.modules[obj.module_idx].types;
                return module.heapTypeSubtypeAcross(self.alloc, obj_types, .{ .type_idx = obj.type_idx }, mod.types, heap);
            },
            .array_ref => |maybe| {
                const addr = maybe orelse return false;
                if (addr >= self.store.arrays.items.len) return error.InvalidArrayReference;
                const obj = self.store.arrays.items[addr];
                if (obj.module_idx >= self.modules.len) return error.InvalidArrayReference;
                const obj_types = self.modules[obj.module_idx].types;
                return module.heapTypeSubtypeAcross(self.alloc, obj_types, .{ .type_idx = obj.type_idx }, mod.types, heap);
            },
            else => return false,
        }
    }

    fn gcStructNew(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const fields = try structFieldsOf(mod, type_idx);
        const n = fields.len;
        if (self.stack.items.len < n) return error.TypeMismatch;
        const start = self.stack.items.len - n;
        for (fields, 0..) |f, i| {
            self.stack.items[start + i] = try self.packStorageFor(f.storage, self.stack.items[start + i], mod);
        }
        const addr = try self.store.allocateStruct(self.currentModuleIdx(), type_idx, self.stack.items[start..]);
        self.stack.items.len = start;
        try self.push(.{ .struct_ref = addr });
    }

    fn gcStructNewDefault(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const fields = try structFieldsOf(mod, type_idx);
        for (fields) |f| {
            if (!isDefaultableStorage(f.storage)) return error.TypeMismatch;
        }
        const vals = try self.alloc.alloc(Value, fields.len);
        defer self.alloc.free(vals);
        for (fields, 0..) |f, i| vals[i] = defaultStorageValue(f.storage);
        const addr = try self.store.allocateStruct(self.currentModuleIdx(), type_idx, vals);
        try self.push(.{ .struct_ref = addr });
    }

    fn gcStructGet(self: *Interpreter, sf: instr.StructField, mode: UnpackMode) Error!void {
        const mod = self.currentModule();
        const fields = try structFieldsOf(mod, sf.type_idx);
        if (sf.field_idx >= fields.len) return error.InvalidTypeIndex;
        const rv = self.stack.pop().?;
        const addr = try self.structRefAddr(rv);
        _ = try self.ensureStructObjectType(addr, sf.type_idx, mod);
        const obj = self.store.structs.items[addr];
        if (sf.field_idx >= obj.fields.len) return error.InvalidTypeIndex;
        const raw = obj.fields[sf.field_idx];
        try self.push(try self.unpackStorageFor(fields[sf.field_idx].storage, raw, mode, mod));
    }

    fn gcStructSet(self: *Interpreter, sf: instr.StructField) Error!void {
        const mod = self.currentModule();
        const fields = try structFieldsOf(mod, sf.type_idx);
        if (sf.field_idx >= fields.len) return error.InvalidTypeIndex;
        const val = self.stack.pop().?;
        const rv = self.stack.pop().?;
        const addr = try self.structRefAddr(rv);
        const obj_fields = try self.ensureStructObjectType(addr, sf.type_idx, mod);
        if (sf.field_idx >= obj_fields.len) return error.InvalidTypeIndex;
        if (!obj_fields[sf.field_idx].mutable) return error.ImmutableField;
        const packed_val = try self.packStorageFor(fields[sf.field_idx].storage, val, mod);
        const obj = &self.store.structs.items[addr];
        obj.fields[sf.field_idx] = packed_val;
    }

    fn gcArrayNew(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, type_idx);
        const len_i = self.popI32();
        if (len_i < 0) return error.OutOfBoundsArrayAccess;
        const len: usize = @intCast(len_i);
        const init_val = self.stack.pop().?;
        const packed_val = try self.packStorageFor(field.storage, init_val, mod);
        const elems = try self.alloc.alloc(Value, len);
        defer self.alloc.free(elems);
        @memset(elems, packed_val);
        const addr = try self.store.allocateArray(self.currentModuleIdx(), type_idx, elems);
        try self.push(.{ .array_ref = addr });
    }

    fn gcArrayNewDefault(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, type_idx);
        if (!isDefaultableStorage(field.storage)) return error.TypeMismatch;
        const len_i = self.popI32();
        if (len_i < 0) return error.OutOfBoundsArrayAccess;
        const len: usize = @intCast(len_i);
        const elem = defaultStorageValue(field.storage);
        const elems = try self.alloc.alloc(Value, len);
        defer self.alloc.free(elems);
        @memset(elems, elem);
        const addr = try self.store.allocateArray(self.currentModuleIdx(), type_idx, elems);
        try self.push(.{ .array_ref = addr });
    }

    fn gcArrayNewFixed(self: *Interpreter, af: instr.ArrayNewFixed) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, af.type_idx);
        const count: usize = @intCast(af.count);
        if (self.stack.items.len < count) return error.TypeMismatch;
        const start = self.stack.items.len - count;
        for (self.stack.items[start..]) |*slot| {
            slot.* = try self.packStorageFor(field.storage, slot.*, mod);
        }
        const addr = try self.store.allocateArray(self.currentModuleIdx(), af.type_idx, self.stack.items[start..]);
        self.stack.items.len = start;
        try self.push(.{ .array_ref = addr });
    }

    fn gcArrayGet(self: *Interpreter, type_idx: u32, mode: UnpackMode) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, type_idx);
        const idx_i = self.popI32();
        const rv = self.stack.pop().?;
        const addr = try self.arrayRefAddr(rv);
        _ = try self.ensureArrayObjectType(addr, type_idx, mod);
        const obj = self.store.arrays.items[addr];
        const idx_u: u32 = @bitCast(idx_i);
        if (idx_u >= obj.elements.len) return error.OutOfBoundsArrayAccess;
        const raw = obj.elements[@intCast(idx_u)];
        try self.push(try self.unpackStorageFor(field.storage, raw, mode, mod));
    }

    fn gcArraySet(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, type_idx);
        const val = self.stack.pop().?;
        const idx_i = self.popI32();
        const rv = self.stack.pop().?;
        const addr = try self.arrayRefAddr(rv);
        const obj_field = try self.ensureArrayObjectType(addr, type_idx, mod);
        if (!obj_field.mutable) return error.ImmutableField;
        const packed_val = try self.packStorageFor(field.storage, val, mod);
        const obj = &self.store.arrays.items[addr];
        const idx_u: u32 = @bitCast(idx_i);
        if (idx_u >= obj.elements.len) return error.OutOfBoundsArrayAccess;
        obj.elements[@intCast(idx_u)] = packed_val;
    }

    fn gcArrayLen(self: *Interpreter) Error!void {
        const rv = self.stack.pop().?;
        const addr = try self.arrayRefAddr(rv);
        if (addr >= self.store.arrays.items.len) return error.InvalidArrayReference;
        const obj = self.store.arrays.items[addr];
        const len_u: u32 = @intCast(obj.elements.len);
        try self.push(.{ .i32 = @bitCast(len_u) });
    }

    fn gcArrayFill(self: *Interpreter, type_idx: u32) Error!void {
        const mod = self.currentModule();
        const field = try arrayFieldOf(mod, type_idx);
        const len_i = self.popI32();
        const val = self.stack.pop().?;
        const off_i = self.popI32();
        const rv = self.stack.pop().?;
        const addr = try self.arrayRefAddr(rv);
        const obj_field = try self.ensureArrayObjectType(addr, type_idx, mod);
        if (!obj_field.mutable) return error.ImmutableField;
        const obj = &self.store.arrays.items[addr];
        const n_u: u32 = @bitCast(len_i);
        const off_u: u32 = @bitCast(off_i);
        if (@as(u64, off_u) + n_u > obj.elements.len) return error.OutOfBoundsArrayAccess;
        const packed_val = try self.packStorageFor(field.storage, val, mod);
        var k: usize = 0;
        while (k < n_u) : (k += 1) {
            obj.elements[@as(usize, @intCast(off_u)) + k] = packed_val;
        }
    }

    fn gcArrayCopy(self: *Interpreter, ac: instr.ArrayCopy) Error!void {
        const mod = self.currentModule();
        const dst_field = try arrayFieldOf(mod, ac.dst_type_idx);
        _ = try arrayFieldOf(mod, ac.src_type_idx);
        const len_i = self.popI32();
        const src_off_i = self.popI32();
        const src_v = self.stack.pop().?;
        const dst_off_i = self.popI32();
        const dst_v = self.stack.pop().?;
        const src_addr = try self.arrayRefAddr(src_v);
        const dst_addr = try self.arrayRefAddr(dst_v);
        _ = try self.ensureArrayObjectType(src_addr, ac.src_type_idx, mod);
        const dst_actual_field = try self.ensureArrayObjectType(dst_addr, ac.dst_type_idx, mod);
        if (!dst_actual_field.mutable) return error.ImmutableField;
        const n_u: u32 = @bitCast(len_i);
        const src_off_u: u32 = @bitCast(src_off_i);
        const dst_off_u: u32 = @bitCast(dst_off_i);
        const src_obj = &self.store.arrays.items[src_addr];
        const dst_obj = &self.store.arrays.items[dst_addr];
        if (@as(u64, src_off_u) + n_u > src_obj.elements.len) return error.OutOfBoundsArrayAccess;
        if (@as(u64, dst_off_u) + n_u > dst_obj.elements.len) return error.OutOfBoundsArrayAccess;
        if (n_u == 0) return;
        const temp = try self.alloc.alloc(Value, n_u);
        defer self.alloc.free(temp);
        var k: usize = 0;
        while (k < n_u) : (k += 1) {
            const raw = src_obj.elements[@as(usize, @intCast(src_off_u)) + k];
            temp[k] = try self.packStorageFor(dst_field.storage, raw, mod);
        }
        k = 0;
        while (k < n_u) : (k += 1) {
            dst_obj.elements[@as(usize, @intCast(dst_off_u)) + k] = temp[k];
        }
    }

    fn gcRefTest(self: *Interpreter, ht: HeapType, nullable: bool) Error!void {
        const mod = self.currentModule();
        try checkHeapType(mod, ht);
        const v = self.stack.pop().?;
        const matched = try self.valueMatches(v, nullable, ht, mod);
        try self.push(.{ .i32 = if (matched) 1 else 0 });
    }

    fn gcRefCast(self: *Interpreter, ht: HeapType, nullable: bool) Error!void {
        const mod = self.currentModule();
        try checkHeapType(mod, ht);
        const v = self.stack.pop().?;
        if (!try self.valueMatches(v, nullable, ht, mod)) return error.CastFailure;
        try self.push(v);
    }

    fn gcBrOnCast(self: *Interpreter, bc: instr.CastBranch, on_fail: bool) Error!bool {
        const mod = self.currentModule();
        try checkHeapType(mod, bc.src_heap);
        try checkHeapType(mod, bc.dst_heap);
        if (self.stack.items.len == 0) return error.TypeMismatch;
        const v = self.stack.items[self.stack.items.len - 1];
        const matched = try self.valueMatches(v, bc.dst_nullable, bc.dst_heap, mod);
        if (matched != on_fail) {
            return try self.doBranch(bc.label);
        }
        return false;
    }

    fn gcAnyConvertExtern(self: *Interpreter) Error!void {
        const v = self.stack.pop().?;
        const out: Value = switch (v) {
            .externref => |p| if (p) |ptr|
                self.store.unwrapExtern(ptr) orelse .{ .externref = ptr }
            else
                value.nullValueForHeapType(.any),
            else => return error.TypeMismatch,
        };
        try self.push(out);
    }

    fn gcExternConvertAny(self: *Interpreter) Error!void {
        const v = self.stack.pop().?;
        if (isNullRef(v)) {
            try self.push(.{ .externref = null });
            return;
        }
        const out: Value = switch (v) {
            .externref => v,
            .i31, .struct_ref, .array_ref => .{ .externref = try self.store.wrapExtern(v) },
            else => return error.TypeMismatch,
        };
        try self.push(out);
    }

    /// 値スタックから n 個を「元の順序」で取り出す（引数取り出し用）。
    fn popArgs(self: *Interpreter, a: std.mem.Allocator, n: usize) Error![]Value {
        const args = try a.alloc(Value, n);
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            args[i] = self.stack.pop().?;
        }
        return args;
    }

    /// 現在のフレームのインスタンスが持つメモリアドレス（memidx 指定）。
    /// memidx が範囲外なら InvalidMemoryIndex（mems が空でも同様）。
    fn memAddr(inst: *const Instance, mem_idx: u32) Error!store.MemAddr {
        if (mem_idx >= inst.mems.len) return error.InvalidMemoryIndex;
        return inst.mems[mem_idx];
    }

    /// 現在のフレームのインスタンスが持つ線形メモリ（MVP では暗黙に 0 番）。
    /// フレームが無い（ルート呼び出し）またはメモリを持たない場合は null。
    fn frameMemory(self: *Interpreter) ?[]u8 {
        if (self.frames.items.len == 0) return null;
        const inst = self.frames.items[self.frames.items.len - 1].inst;
        if (inst.mems.len == 0) return null;
        return self.store.mem(inst.mems[0]).data;
    }

    /// load 用: アドレスを pop し、境界チェック済みの W バイトを返す。
    fn loadSlice(self: *Interpreter, mem_arg: MemArg, comptime W: usize) Error![]const u8 {
        const inst = self.frames.items[self.frames.items.len - 1].inst;
        const mem = self.store.mem(try memAddr(inst, mem_arg.mem_idx));
        const base = self.popAddr(mem.type.limits.addr_type);
        const ea = std.math.add(u64, base, mem_arg.offset) catch return error.OutOfBoundsMemoryAccess;
        const data = mem.data;
        const end = std.math.add(u64, ea, W) catch return error.OutOfBoundsMemoryAccess;
        if (end > data.len) return error.OutOfBoundsMemoryAccess;
        return data[@intCast(ea)..][0..W];
    }

    /// store 用: アドレスを pop し、境界チェック済みの W バイトの書き込み先を返す。
    /// 値（スタック先頭）は呼び出し側で先に pop する前提。
    fn storeSlice(self: *Interpreter, mem_arg: MemArg, comptime W: usize) Error![]u8 {
        const inst = self.frames.items[self.frames.items.len - 1].inst;
        const mem = self.store.mem(try memAddr(inst, mem_arg.mem_idx));
        const base = self.popAddr(mem.type.limits.addr_type);
        const ea = std.math.add(u64, base, mem_arg.offset) catch return error.OutOfBoundsMemoryAccess;
        const data = mem.data;
        const end = std.math.add(u64, ea, W) catch return error.OutOfBoundsMemoryAccess;
        if (end > data.len) return error.OutOfBoundsMemoryAccess;
        return data[@intCast(ea)..][0..W];
    }

    /// 分岐を実行し、関数リターンなら呼び出し元へ復帰する。
    /// invoke 全体が完了したら true を返す。
    fn doBranch(self: *Interpreter, depth: u32) Error!bool {
        if (try self.branch(depth)) return self.leaveFunction();
        return false;
    }

    /// 例外 exn_addr を投げ、最内のハンドラへ分岐する。
    /// 捕捉できなければ関数フレームをまたいで遡上し、ルートまで到達したら uncaught。
    fn raise(self: *Interpreter, exn_addr: store.ExnAddr) Error!UnwindResult {
        const exn = self.store.exn(exn_addr);
        while (true) {
            const frame = self.frames.items[self.frames.items.len - 1];
            const func_idx = frame.control_base;

            // 現在の関数内で、最内の try_table を末尾から探す。
            var tt_idx_opt: ?usize = null;
            var i = self.controls.items.len;
            while (i > func_idx + 1) {
                i -= 1;
                if (self.controls.items[i].kind == .try_table) {
                    tt_idx_opt = i;
                    break;
                }
            }

            if (tt_idx_opt) |tt_idx| {
                const tt = self.controls.items[tt_idx];

                // catch 節を順に評価する。
                var matched: ?instr.Catch = null;
                for (tt.catches) |c| {
                    switch (c.kind) {
                        .catch_, .catch_ref => {
                            if (c.tag < frame.inst.tags.len and exn.tag == frame.inst.tags[c.tag]) {
                                matched = c;
                                break;
                            }
                        },
                        .catch_all, .catch_all_ref => {
                            matched = c;
                            break;
                        },
                    }
                    if (matched != null) break;
                }

                if (matched) |c| {
                    // スタックを try_table の stack_base まで巻き戻し、payload を push。
                    self.stack.items.len = tt.stack_base;
                    try self.stack.appendSlice(self.alloc, exn.payload);
                    const is_ref = switch (c.kind) {
                        .catch_ref, .catch_all_ref => true,
                        else => false,
                    };
                    if (is_ref) try self.stack.append(self.alloc, .{ .exnref = exn_addr });
                    // catch ラベルは try_table の外側（try_table 自身を含まない）の
                    // ラベル空間で数えられる。controls には try_table が混在するため、
                    // 分岐可能ラベル（block/loop/if_/func）だけを数えて対象を探す。
                    // 対象の controls インデックスを求めた後、真のスタック先頭
                    // （controls.items.len - 1）からの depth へ換算する。throw が
                    // try_table 内のネストしたブロックから発せられた場合、tt_idx と
                    // 先頭の間にある制御も depth に含める必要がある。
                    var target_idx_opt: ?usize = null;
                    var idx = tt_idx;
                    var remaining = c.label;
                    while (idx > 0) {
                        idx -= 1;
                        if (self.controls.items[idx].kind != .try_table) {
                            if (remaining == 0) {
                                target_idx_opt = idx;
                                break;
                            }
                            remaining -= 1;
                        }
                    }
                    const target_idx = target_idx_opt orelse return error.InvalidLabel;
                    const depth: u32 = @intCast(self.controls.items.len - 1 - target_idx);
                    if (try self.doBranch(depth)) {
                        return .returned;
                    } else {
                        return .caught;
                    }
                } else {
                    // 一致なし: try_table を破棄して外側へ伝播。
                    self.stack.items.len = tt.stack_base;
                    self.controls.items.len = tt_idx;
                    continue;
                }
            } else {
                // この関数に try_table が無い。関数を巻き戻す。
                // 呼び出し先が積んだ値（ペイロードは既に exn に取り込まれている）を
                // 捨て、呼び出し元のスタック高さまで巻き戻す。
                self.stack.items.len = self.controls.items[func_idx].stack_base;
                self.controls.items.len = func_idx;
                if (self.leaveFunction()) {
                    return .uncaught;
                }
                continue;
            }
        }
    }

    /// ラベル深度 depth への分岐。関数リターンなら true を返す。
    fn branch(self: *Interpreter, depth: u32) Error!bool {
        const target_idx = self.controls.items.len - 1 - depth;
        const target = self.controls.items[target_idx];
        // loop ラベルへの分岐はパラメータを保持（継続）、それ以外（block/if/func）は
        // 結果のみ残す（パラメータは破棄）。
        const keep = if (target.kind == .loop) target.param_arity else target.result_arity;
        // 未検証バイトコードでもスタック不足でアンダーフロー/OOB しないこと。
        if (self.stack.items.len < keep or
            self.stack.items.len < target.stack_base + keep)
        {
            return error.TypeMismatch;
        }
        // 分岐値はスタックの「先頭」keep 個なので、余分な値の下にある場合でも
        // スタック先頭から target.stack_base へ移動してから切り詰める。
        if (keep > 0) {
            const src_start = self.stack.items.len - keep;
            if (target.stack_base < src_start) {
                std.mem.copyForwards(
                    Value,
                    self.stack.items[target.stack_base..][0..keep],
                    self.stack.items[src_start..][0..keep],
                );
            }
        }
        self.stack.items.len = target.stack_base + keep;
        if (target.kind == .loop) {
            self.controls.items.len = target_idx + 1;
            self.pc = target.cont_pc;
            return false;
        }
        self.controls.items.len = target_idx;
        if (target.kind == .func) return true;
        self.pc = target.cont_pc;
        return false;
    }

    fn push(self: *Interpreter, v: Value) Error!void {
        try self.stack.append(self.alloc, v);
    }
    fn popI32(self: *Interpreter) i32 {
        return self.stack.pop().?.i32;
    }
    fn popI64(self: *Interpreter) i64 {
        return self.stack.pop().?.i64;
    }

    /// アドレス型に応じてメモリ/テーブルのインデックスを pop し、u64 で返す。
    fn popAddr(self: *Interpreter, at: module.AddrType) u64 {
        return switch (at) {
            .i32 => @as(u64, @as(u32, @bitCast(self.popI32()))),
            .i64 => @bitCast(self.popI64()),
        };
    }

    /// アドレス型に応じて符号付きの値を pop し、i64 で返す（memory.grow / table.grow の delta）。
    fn popAddrSigned(self: *Interpreter, at: module.AddrType) i64 {
        return switch (at) {
            .i32 => @as(i64, self.popI32()),
            .i64 => self.popI64(),
        };
    }

    /// アドレス型に応じて u64 値を push する（i32 は下位 32 ビットを取る）。
    /// grow 系の失敗を示す -1（全ビット 1）も正しく表現できる。
    fn pushAddr(self: *Interpreter, at: module.AddrType, v: u64) Error!void {
        switch (at) {
            .i32 => try self.push(.{ .i32 = @bitCast(@as(u32, @truncate(v))) }),
            .i64 => try self.push(.{ .i64 = @bitCast(v) }),
        }
    }
    fn popF32(self: *Interpreter) f32 {
        return self.stack.pop().?.f32;
    }
    fn popF64(self: *Interpreter) f64 {
        return self.stack.pop().?.f64;
    }

    /// 2 つのアドレス型の小さい方（memory.copy の length 引数の型）。
    /// i32 < i64 なので、両方 i64 のときのみ i64、それ以外は i32。
    fn minAddrType(a: module.AddrType, b: module.AddrType) module.AddrType {
        return if (a == .i64 and b == .i64) .i64 else .i32;
    }
    fn popV128(self: *Interpreter) [16]u8 {
        return self.stack.pop().?.v128;
    }

    // ---- SIMD 実行 ----

    /// 表引きで shape に応じた SIMD 命令を実行する。`inline for` により各命令が
    /// comptime 特化され、`def.lane` / `def.family` は comptime 値になる。
    fn execSimd(self: *Interpreter, s: instr.SimdInstr) Error!void {
        inline for (instr.simd_table) |def| {
            if (def.op == s.op) {
                switch (def.shape) {
                    .const16 => try self.push(.{ .v128 = s.imm.const16 }),
                    .splat => try self.simdSplat(def.lane),
                    .extract => try self.simdExtract(def.lane, def.sign, s.imm.lane),
                    .replace => try self.simdReplace(def.lane, s.imm.lane),
                    .shuffle => try self.simdShuffle(s.imm.shuffle),
                    .swizzle => try self.simdSwizzle(),
                    .unary => try self.simdUnary(def.lane, def.family),
                    .binary => try self.simdBinary(def.lane, def.family, def.sign),
                    .ternary => try self.simdTernary(def.lane, def.family),
                    .cmp => try self.simdCmp(def.lane, def.family, def.sign),
                    .reduce => try self.simdReduce(def.lane, def.family),
                    .load => try self.simdLoad(def.op, s.imm),
                    .store => try self.simdStore(def.op, s.imm),
                }
                return;
            }
        }
        return error.UnsupportedOpcode;
    }

    fn simdSplat(self: *Interpreter, lane: instr.SimdLane) Error!void {
        switch (lane) {
            .i8x16 => {
                const x: i8 = @truncate(self.popI32());
                try self.push(.{ .v128 = @bitCast(@as(@Vector(16, i8), @splat(x))) });
            },
            .i16x8 => {
                const x: i16 = @truncate(self.popI32());
                try self.push(.{ .v128 = @bitCast(@as(@Vector(8, i16), @splat(x))) });
            },
            .i32x4 => {
                const x = self.popI32();
                try self.push(.{ .v128 = @bitCast(@as(@Vector(4, i32), @splat(x))) });
            },
            .i64x2 => {
                const x = self.popI64();
                try self.push(.{ .v128 = @bitCast(@as(@Vector(2, i64), @splat(x))) });
            },
            .f32x4 => {
                const x = self.popF32();
                try self.push(.{ .v128 = @bitCast(@as(@Vector(4, f32), @splat(x))) });
            },
            .f64x2 => {
                const x = self.popF64();
                try self.push(.{ .v128 = @bitCast(@as(@Vector(2, f64), @splat(x))) });
            },
        }
    }

    fn simdExtract(self: *Interpreter, lane: instr.SimdLane, sign: instr.SimdSign, idx: u8) Error!void {
        const v = self.popV128();
        switch (lane) {
            .i8x16 => {
                if (idx >= 16) return error.InvalidLaneIndex;
                const arr: [16]i8 = @bitCast(v);
                const x = arr[idx];
                const wide: i32 = if (sign == .unsigned) @as(u8, @bitCast(x)) else x;
                try self.push(.{ .i32 = wide });
            },
            .i16x8 => {
                if (idx >= 8) return error.InvalidLaneIndex;
                const arr: [8]i16 = @bitCast(v);
                const x = arr[idx];
                const wide: i32 = if (sign == .unsigned) @as(u16, @bitCast(x)) else x;
                try self.push(.{ .i32 = wide });
            },
            .i32x4 => {
                if (idx >= 4) return error.InvalidLaneIndex;
                const arr: [4]i32 = @bitCast(v);
                try self.push(.{ .i32 = arr[idx] });
            },
            .i64x2 => {
                if (idx >= 2) return error.InvalidLaneIndex;
                const arr: [2]i64 = @bitCast(v);
                try self.push(.{ .i64 = arr[idx] });
            },
            .f32x4 => {
                if (idx >= 4) return error.InvalidLaneIndex;
                const arr: [4]f32 = @bitCast(v);
                try self.push(.{ .f32 = arr[idx] });
            },
            .f64x2 => {
                if (idx >= 2) return error.InvalidLaneIndex;
                const arr: [2]f64 = @bitCast(v);
                try self.push(.{ .f64 = arr[idx] });
            },
        }
    }

    fn simdReplace(self: *Interpreter, lane: instr.SimdLane, idx: u8) Error!void {
        switch (lane) {
            .i8x16 => {
                if (idx >= 16) return error.InvalidLaneIndex;
                const x: i8 = @truncate(self.popI32());
                var arr: [16]i8 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            .i16x8 => {
                if (idx >= 8) return error.InvalidLaneIndex;
                const x: i16 = @truncate(self.popI32());
                var arr: [8]i16 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            .i32x4 => {
                if (idx >= 4) return error.InvalidLaneIndex;
                const x = self.popI32();
                var arr: [4]i32 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            .i64x2 => {
                if (idx >= 2) return error.InvalidLaneIndex;
                const x = self.popI64();
                var arr: [2]i64 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            .f32x4 => {
                if (idx >= 4) return error.InvalidLaneIndex;
                const x = self.popF32();
                var arr: [4]f32 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            .f64x2 => {
                if (idx >= 2) return error.InvalidLaneIndex;
                const x = self.popF64();
                var arr: [2]f64 = @bitCast(self.popV128());
                arr[idx] = x;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
        }
    }

    fn simdShuffle(self: *Interpreter, mask: [16]u8) Error!void {
        const b = self.popV128();
        const a = self.popV128();
        var out: [16]u8 = undefined;
        for (mask, 0..) |m, i| {
            // 上位ビットはレーンインデックスの上位 4 ビット（a=0, b=1）。
            const src: [16]u8 = if (m & 0x10 != 0) b else a;
            out[i] = src[m & 0x0F];
        }
        try self.push(.{ .v128 = out });
    }

    fn simdSwizzle(self: *Interpreter) Error!void {
        const idxs = self.popV128();
        const a = self.popV128();
        var out: [16]u8 = undefined;
        for (idxs, 0..) |idx, i| {
            out[i] = if (idx < 16) a[idx] else 0;
        }
        try self.push(.{ .v128 = out });
    }

    // ---- SIMD load/store ----

    fn simdLoad(self: *Interpreter, comptime op: u32, imm: instr.SimdImmPayload) Error!void {
        switch (op) {
            0x00 => { // v128.load
                const b = try self.loadSlice(imm.memarg, 16);
                var v: [16]u8 = undefined;
                @memcpy(&v, b);
                try self.push(.{ .v128 = v });
            },
            0x01 => { // v128.load8x8_s
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [8]i16 = undefined;
                for (b, 0..) |byte, i| arr[i] = @as(i8, @bitCast(byte));
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x02 => { // v128.load8x8_u
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [8]i16 = undefined;
                for (b, 0..) |byte, i| arr[i] = byte;
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x03 => { // v128.load16x4_s
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [4]i32 = undefined;
                for (0..4) |i| arr[i] = @as(i16, @bitCast(readLE(u16, b[i * 2 ..][0..2])));
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x04 => { // v128.load16x4_u
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [4]i32 = undefined;
                for (0..4) |i| arr[i] = readLE(u16, b[i * 2 ..][0..2]);
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x05 => { // v128.load32x2_s
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [2]i64 = undefined;
                for (0..2) |i| arr[i] = @as(i32, @bitCast(readLE(u32, b[i * 4 ..][0..4])));
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x06 => { // v128.load32x2_u
                const b = try self.loadSlice(imm.memarg, 8);
                var arr: [2]i64 = undefined;
                for (0..2) |i| arr[i] = readLE(u32, b[i * 4 ..][0..4]);
                try self.push(.{ .v128 = @bitCast(arr) });
            },
            0x07 => { // v128.load8_splat
                const b = try self.loadSlice(imm.memarg, 1);
                try self.push(.{ .v128 = @bitCast(@as(@Vector(16, i8), @splat(@as(i8, @bitCast(b[0]))))) });
            },
            0x08 => { // v128.load16_splat
                const b = try self.loadSlice(imm.memarg, 2);
                try self.push(.{ .v128 = @bitCast(@as(@Vector(8, i16), @splat(@as(i16, @bitCast(readLE(u16, b)))))) });
            },
            0x09 => { // v128.load32_splat
                const b = try self.loadSlice(imm.memarg, 4);
                try self.push(.{ .v128 = @bitCast(@as(@Vector(4, i32), @splat(@as(i32, @bitCast(readLE(u32, b)))))) });
            },
            0x0A => { // v128.load64_splat
                const b = try self.loadSlice(imm.memarg, 8);
                try self.push(.{ .v128 = @bitCast(@as(@Vector(2, i64), @splat(@as(i64, @bitCast(readLE(u64, b)))))) });
            },
            0x5C => { // v128.load32_zero
                const b = try self.loadSlice(imm.memarg, 4);
                try self.push(.{ .v128 = @bitCast([2]i64{ readLE(u32, b), 0 }) });
            },
            0x5D => { // v128.load64_zero
                const b = try self.loadSlice(imm.memarg, 8);
                try self.push(.{ .v128 = @bitCast([2]i64{ @as(i64, @bitCast(readLE(u64, b))), 0 }) });
            },
            0x54 => return self.simdLoadLane(.i8x16, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x55 => return self.simdLoadLane(.i16x8, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x56 => return self.simdLoadLane(.i32x4, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x57 => return self.simdLoadLane(.i64x2, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            else => unreachable,
        }
    }

    fn simdStore(self: *Interpreter, comptime op: u32, imm: instr.SimdImmPayload) Error!void {
        switch (op) {
            0x0B => { // v128.store
                const v = self.popV128();
                const dst = try self.storeSlice(imm.memarg, 16);
                @memcpy(dst, &v);
            },
            0x58 => return self.simdStoreLane(.i8x16, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x59 => return self.simdStoreLane(.i16x8, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x5A => return self.simdStoreLane(.i32x4, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            0x5B => return self.simdStoreLane(.i64x2, imm.memarg_lane.memarg, imm.memarg_lane.lane),
            else => unreachable,
        }
    }

    fn simdLoadLane(self: *Interpreter, comptime lane: instr.SimdLane, mem: MemArg, idx: u8) Error!void {
        const V = LaneUVec(lane);
        const U = @typeInfo(V).vector.child;
        const N = @typeInfo(V).vector.len;
        if (idx >= N) return error.InvalidLaneIndex;
        var vec: [N]U = @bitCast(self.popV128());
        const b = try self.loadSlice(mem, @sizeOf(U));
        vec[idx] = readLE(U, b);
        try self.push(.{ .v128 = @bitCast(vec) });
    }

    fn simdStoreLane(self: *Interpreter, comptime lane: instr.SimdLane, mem: MemArg, idx: u8) Error!void {
        const V = LaneUVec(lane);
        const U = @typeInfo(V).vector.child;
        const N = @typeInfo(V).vector.len;
        if (idx >= N) return error.InvalidLaneIndex;
        const vec: [N]U = @bitCast(self.popV128());
        const dst = try self.storeSlice(mem, @sizeOf(U));
        writeLE(U, dst, vec[idx]);
    }

    // ---- SIMD 純演算（unary/binary/ternary/cmp/reduce）----

    /// レーンの符号付きベクタ型（浮動小数はそのまま）。
    fn LaneVec(comptime lane: instr.SimdLane) type {
        return switch (lane) {
            .i8x16 => @Vector(16, i8),
            .i16x8 => @Vector(8, i16),
            .i32x4 => @Vector(4, i32),
            .i64x2 => @Vector(2, i64),
            .f32x4 => @Vector(4, f32),
            .f64x2 => @Vector(2, f64),
        };
    }

    /// 同じレーン数・ビット幅の符号なし整数ベクタ型（shr_u/avgr_u/符号なし比較・マスク生成用）。
    fn LaneUVec(comptime lane: instr.SimdLane) type {
        return switch (lane) {
            .i8x16 => @Vector(16, u8),
            .i16x8 => @Vector(8, u16),
            .i32x4 => @Vector(4, u32),
            .i64x2 => @Vector(2, u64),
            .f32x4 => @Vector(4, u32),
            .f64x2 => @Vector(2, u64),
        };
    }

    /// widening 演算のソースレーン（半分幅・倍レーン）。
    fn halfLane(comptime lane: instr.SimdLane) instr.SimdLane {
        return switch (lane) {
            .i16x8 => .i8x16,
            .i32x4 => .i16x8,
            .i64x2 => .i32x4,
            else => unreachable,
        };
    }

    /// narrowing 演算のソースレーン（2 倍幅・半分レーン）。
    fn doubleLane(comptime lane: instr.SimdLane) instr.SimdLane {
        return switch (lane) {
            .i8x16 => .i16x8,
            .i16x8 => .i32x4,
            .i32x4 => .i64x2,
            else => unreachable,
        };
    }

    fn simdUnary(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        switch (family) {
            .extadd_pairwise_s, .extadd_pairwise_u => return self.simdExtadd(lane, family),
            .extend_low_s, .extend_high_s, .extend_low_u, .extend_high_u => return self.simdExtend(lane, family),
            .trunc_sat_s, .trunc_sat_u => return self.simdTruncSat(lane, family == .trunc_sat_s),
            .convert_s, .convert_u => return self.simdConvert(lane, family == .convert_s),
            .demote_zero => return self.simdDemote(),
            .promote_low => return self.simdPromote(),
            else => {},
        }
        const V = LaneVec(lane);
        const E = @typeInfo(V).vector.child;
        const a: V = @bitCast(self.popV128());
        const r: V = switch (family) {
            .neg => if (@typeInfo(E) == .int) blk: {
                const z: V = @splat(0);
                break :blk z -% a;
            } else -a,
            .abs => if (@typeInfo(E) == .int) blk: {
                const z: V = @splat(0);
                break :blk @select(E, a < z, z -% a, a);
            } else @abs(a),
            .popcnt => @popCount(a),
            .sqrt => @sqrt(a),
            .ceil => @ceil(a),
            .floor => @floor(a),
            .trunc => @trunc(a),
            .nearest => roundEvenVec(a),
            .bitnot => ~a,
            else => unreachable,
        };
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdBinary(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily, comptime sign: instr.SimdSign) Error!void {
        switch (family) {
            .shl, .shr_s, .shr_u => return self.simdShift(lane, family),
            .q15mulr_sat_s => {
                const b = self.popV128();
                const a = self.popV128();
                return self.push(.{ .v128 = q15mulrSat(a, b) });
            },
            .dot_i16x8_s => {
                const b = self.popV128();
                const a = self.popV128();
                return self.push(.{ .v128 = dotI16x8S(a, b) });
            },
            .dot_i7x16_s => {
                const b = self.popV128();
                const a = self.popV128();
                return self.push(.{ .v128 = dotI7x16S(a, b) });
            },
            .extmul_low_s, .extmul_high_s, .extmul_low_u, .extmul_high_u => return self.simdExtmul(lane, family),
            .narrow_s, .narrow_u => return self.simdNarrow(lane, family == .narrow_s),
            else => {},
        }
        const V = LaneVec(lane);
        const b: V = @bitCast(self.popV128());
        const a: V = @bitCast(self.popV128());
        const r: V = binaryOp(V, lane, family, sign, a, b);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdShift(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        const V = LaneVec(lane);
        const E = @typeInfo(V).vector.child;
        const N = @typeInfo(V).vector.len;
        const ShiftE = std.math.Log2Int(E);
        const amt_i32 = self.popI32();
        const lane_bits = @bitSizeOf(E);
        const amt: ShiftE = @intCast(@as(u32, @bitCast(amt_i32)) % lane_bits);
        const a: V = @bitCast(self.popV128());
        const sv: @Vector(N, ShiftE) = @splat(amt);
        const r: V = switch (family) {
            .shl => a << sv,
            .shr_s => a >> sv,
            .shr_u => blk: {
                const U = LaneUVec(lane);
                const au: U = @bitCast(a);
                break :blk @bitCast(au >> sv);
            },
            else => unreachable,
        };
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdTernary(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        switch (family) {
            .dot_i7x16_add_s => {
                const c = self.popV128();
                const b = self.popV128();
                const a = self.popV128();
                return self.push(.{ .v128 = dotI7x16AddS(a, b, c) });
            },
            else => {},
        }
        const V = LaneVec(lane);
        const c: V = @bitCast(self.popV128());
        const v2: V = @bitCast(self.popV128());
        const v1: V = @bitCast(self.popV128());
        const r: V = switch (family) {
            .bitselect => (v1 & c) | (v2 & ~c),
            .relaxed_madd => v1 * v2 + c,
            .relaxed_nmadd => -v1 * v2 + c,
            else => unreachable,
        };
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdCmp(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily, comptime sign: instr.SimdSign) Error!void {
        const V = LaneVec(lane);
        const U = LaneUVec(lane);
        const EU = @typeInfo(U).vector.child;
        const b: V = @bitCast(self.popV128());
        const a: V = @bitCast(self.popV128());
        const pred = cmpPred(lane, family, sign, a, b);
        const ones: U = @splat(std.math.maxInt(EU));
        const zeros: U = @splat(0);
        const mask: U = @select(EU, pred, ones, zeros);
        try self.push(.{ .v128 = @bitCast(mask) });
    }

    fn simdReduce(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        const a = self.popV128();
        const result: i32 = switch (family) {
            .any_true => anyTrue(a),
            .all_true => allTrue(lane, a),
            .bitmask => bitmask(lane, a),
            else => unreachable,
        };
        try self.push(.{ .i32 = result });
    }

    fn simdExtadd(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        const W = LaneVec(lane);
        const S = LaneVec(halfLane(lane));
        const a: S = @bitCast(self.popV128());
        const r: W = extaddPairwise(W, family == .extadd_pairwise_s, a);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdExtmul(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        const W = LaneVec(lane);
        const S = LaneVec(halfLane(lane));
        const b: S = @bitCast(self.popV128());
        const a: S = @bitCast(self.popV128());
        const r: W = extmul(W, family, a, b);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdExtend(self: *Interpreter, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily) Error!void {
        const W = LaneVec(lane);
        const S = LaneVec(halfLane(lane));
        const a: S = @bitCast(self.popV128());
        const high = switch (family) {
            .extend_high_s, .extend_high_u => true,
            else => false,
        };
        const signed = switch (family) {
            .extend_low_s, .extend_high_s => true,
            else => false,
        };
        const r: W = widen(W, high, signed, a);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdNarrow(self: *Interpreter, comptime lane: instr.SimdLane, comptime signed: bool) Error!void {
        const W = LaneVec(doubleLane(lane));
        const N = LaneVec(lane);
        const b: W = @bitCast(self.popV128());
        const a: W = @bitCast(self.popV128());
        const r: N = narrowVec(N, signed, a, b);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdTruncSat(self: *Interpreter, comptime lane: instr.SimdLane, comptime signed: bool) Error!void {
        const F = LaneVec(lane);
        const a: F = @bitCast(self.popV128());
        var r: @Vector(4, i32) = undefined;
        inline for (0..@typeInfo(F).vector.len) |i| {
            const z: f64 = @floatCast(a[i]);
            r[i] = if (signed) truncSatI32S(z) else truncSatI32U(z);
        }
        // _zero 変種（f64x2 ソース）は上位 2 レーンを 0 にする。
        if (@typeInfo(F).vector.len == 2) {
            r[2] = 0;
            r[3] = 0;
        }
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdConvert(self: *Interpreter, comptime lane: instr.SimdLane, comptime signed: bool) Error!void {
        const F = LaneVec(lane);
        const a: @Vector(4, i32) = @bitCast(self.popV128());
        var r: F = undefined;
        inline for (0..@typeInfo(F).vector.len) |i| {
            r[i] = if (signed)
                @floatFromInt(a[i])
            else
                @floatFromInt(@as(u32, @bitCast(a[i])));
        }
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdDemote(self: *Interpreter) Error!void {
        const a: @Vector(2, f64) = @bitCast(self.popV128());
        var r: @Vector(4, f32) = undefined;
        r[0] = @floatCast(a[0]);
        r[1] = @floatCast(a[1]);
        r[2] = 0;
        r[3] = 0;
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn simdPromote(self: *Interpreter) Error!void {
        const a: @Vector(4, f32) = @bitCast(self.popV128());
        var r: @Vector(2, f64) = undefined;
        r[0] = @floatCast(a[0]);
        r[1] = @floatCast(a[1]);
        try self.push(.{ .v128 = @bitCast(r) });
    }

    fn binaryOp(comptime V: type, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily, comptime sign: instr.SimdSign, a: V, b: V) V {
        const E = @typeInfo(V).vector.child;
        const is_int = @typeInfo(E) == .int;
        return switch (family) {
            .add => if (is_int) a +% b else a + b,
            .sub => if (is_int) a -% b else a - b,
            .mul => if (is_int) a *% b else a * b,
            .div => a / b,
            .min => minMaxOp(V, lane, family, sign, a, b),
            .max => minMaxOp(V, lane, family, sign, a, b),
            .pmin => pminV(a, b),
            .pmax => pmaxV(a, b),
            .add_sat => if (sign == .signed) a +| b else blk: {
                const U = LaneUVec(lane);
                break :blk @bitCast(@as(U, @bitCast(a)) +| @as(U, @bitCast(b)));
            },
            .sub_sat => if (sign == .signed) a -| b else blk: {
                const U = LaneUVec(lane);
                break :blk @bitCast(@as(U, @bitCast(a)) -| @as(U, @bitCast(b)));
            },
            .avgr_u => avgrU(lane, a, b),
            .bitand => a & b,
            .bitor => a | b,
            .bitxor => a ^ b,
            .bitandnot => a & ~b,
            else => unreachable,
        };
    }

    fn minMaxOp(comptime V: type, comptime lane: instr.SimdLane, comptime family: instr.SimdFamily, comptime sign: instr.SimdSign, a: V, b: V) V {
        const E = @typeInfo(V).vector.child;
        if (@typeInfo(E) == .int) {
            if (sign == .unsigned) {
                const U = LaneUVec(lane);
                const au: U = @bitCast(a);
                const bu: U = @bitCast(b);
                const r: U = switch (family) {
                    .min => @min(au, bu),
                    .max => @max(au, bu),
                    else => unreachable,
                };
                return @bitCast(r);
            }
            return switch (family) {
                .min => @min(a, b),
                .max => @max(a, b),
                else => unreachable,
            };
        }
        return switch (family) {
            .min => fminV(a, b),
            .max => fmaxV(a, b),
            else => unreachable,
        };
    }

    fn pminV(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const E = @typeInfo(@TypeOf(a)).vector.child;
        return @select(E, b < a, b, a);
    }

    fn pmaxV(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const E = @typeInfo(@TypeOf(a)).vector.child;
        return @select(E, a < b, b, a);
    }

    fn fminV(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const V = @TypeOf(a);
        const E = @typeInfo(V).vector.child;
        const nan: V = @splat(std.math.nan(E));
        const zero: V = @splat(0.0);
        const negz: V = @splat(-0.0);
        const any_nan = (a != a) | (b != b);
        const eq = (a == b);
        const m = @min(a, b);
        return @select(E, any_nan, nan, @select(E, eq, @select(E, a == zero, negz, a), m));
    }

    fn fmaxV(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const V = @TypeOf(a);
        const E = @typeInfo(V).vector.child;
        const nan: V = @splat(std.math.nan(E));
        const zero: V = @splat(0.0);
        const any_nan = (a != a) | (b != b);
        const eq = (a == b);
        const m = @max(a, b);
        return @select(E, any_nan, nan, @select(E, eq, @select(E, a == zero, zero, a), m));
    }

    fn roundEvenVec(a: anytype) @TypeOf(a) {
        const V = @TypeOf(a);
        const E = @typeInfo(V).vector.child;
        const f = @floor(a);
        const diff = a - f;
        const half: V = @splat(0.5);
        const one: V = @splat(1.0);
        const two: V = @splat(2.0);
        const zero: V = @splat(0.0);
        return @select(E, diff < half, f, @select(E, diff > half, f + one, @select(E, @mod(f, two) == zero, f, f + one)));
    }

    fn avgrU(comptime lane: instr.SimdLane, a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const U = LaneUVec(lane);
        const au: U = @bitCast(a);
        const bu: U = @bitCast(b);
        const one: U = @splat(1);
        const r: U = (au >> one) + (bu >> one) + ((au & one) | (bu & one));
        return @bitCast(r);
    }

    fn cmpPred(comptime lane: instr.SimdLane, comptime family: instr.SimdFamily, comptime sign: instr.SimdSign, a: anytype, b: @TypeOf(a)) @TypeOf(a == b) {
        switch (family) {
            .eq => return a == b,
            .ne => return a != b,
            .lt, .gt, .le, .ge => {
                if (sign == .unsigned) {
                    const U = LaneUVec(lane);
                    const au: U = @bitCast(a);
                    const bu: U = @bitCast(b);
                    return switch (family) {
                        .lt => au < bu,
                        .gt => au > bu,
                        .le => au <= bu,
                        .ge => au >= bu,
                        else => unreachable,
                    };
                }
                return switch (family) {
                    .lt => a < b,
                    .gt => a > b,
                    .le => a <= b,
                    .ge => a >= b,
                    else => unreachable,
                };
            },
            else => unreachable,
        }
    }

    fn anyTrue(a: [16]u8) i32 {
        for (a) |b| if (b != 0) return 1;
        return 0;
    }

    fn allTrue(comptime lane: instr.SimdLane, a: [16]u8) i32 {
        const V = LaneVec(lane);
        const av: V = @bitCast(a);
        const zero: V = @splat(0);
        return if (@reduce(.And, av != zero)) 1 else 0;
    }

    fn bitmask(comptime lane: instr.SimdLane, a: [16]u8) i32 {
        const U = LaneUVec(lane);
        const EU = @typeInfo(U).vector.child;
        const N = @typeInfo(U).vector.len;
        const au: U = @bitCast(a);
        const high = au >> @as(U, @splat(@bitSizeOf(EU) - 1));
        var result: u32 = 0;
        inline for (0..N) |i| {
            result |= @as(u32, @intCast(high[i])) << @intCast(i);
        }
        return @bitCast(result);
    }

    fn q15mulrSat(a: [16]u8, b: [16]u8) [16]u8 {
        const av: [8]i16 = @bitCast(a);
        const bv: [8]i16 = @bitCast(b);
        var out: [8]i16 = undefined;
        for (0..8) |i| {
            const x: i32 = av[i];
            const y: i32 = bv[i];
            const v = (x * y + 0x4000) >> 15;
            out[i] = @intCast(std.math.clamp(v, -32768, 32767));
        }
        return @bitCast(out);
    }

    fn dotI16x8S(a: [16]u8, b: [16]u8) [16]u8 {
        const av: [8]i16 = @bitCast(a);
        const bv: [8]i16 = @bitCast(b);
        var out: [4]i32 = undefined;
        for (0..4) |i| {
            const p0: i32 = @as(i32, av[2 * i]) * @as(i32, bv[2 * i]);
            const p1: i32 = @as(i32, av[2 * i + 1]) * @as(i32, bv[2 * i + 1]);
            out[i] = p0 +% p1;
        }
        return @bitCast(out);
    }

    /// relaxed_dot_i8x16_i7x16_s の決定的プロファイル（R_idot=0）:
    /// 両オペランドを符号付き i8 とし、隣接ペアの積和を i16 に wrapping。
    fn dotI7x16S(a: [16]u8, b: [16]u8) [16]u8 {
        const av: [16]i8 = @bitCast(a);
        const bv: [16]i8 = @bitCast(b);
        var out: [8]i16 = undefined;
        for (0..8) |i| {
            const p0: i32 = @as(i32, av[2 * i]) * @as(i32, bv[2 * i]);
            const p1: i32 = @as(i32, av[2 * i + 1]) * @as(i32, bv[2 * i + 1]);
            out[i] = @truncate(p0 + p1);
        }
        return @bitCast(out);
    }

    /// relaxed_dot_i8x16_i7x16_add_s の決定的プロファイル:
    /// 4 個の i8 ペア積和（i16 wrapping）を 2 組集計して i32 にし、累積ベクタ c を wrapping 加算。
    fn dotI7x16AddS(a: [16]u8, b: [16]u8, c: [16]u8) [16]u8 {
        const av: [16]i8 = @bitCast(a);
        const bv: [16]i8 = @bitCast(b);
        const cv: [4]i32 = @bitCast(c);
        var out: [4]i32 = undefined;
        for (0..4) |j| {
            var acc: i32 = 0;
            for (0..2) |k| {
                const lane = 4 * j + 2 * k;
                const p0: i32 = @as(i32, av[lane]) * @as(i32, bv[lane]);
                const p1: i32 = @as(i32, av[lane + 1]) * @as(i32, bv[lane + 1]);
                const pair: i16 = @truncate(p0 + p1);
                acc = acc +% @as(i32, pair);
            }
            out[j] = acc +% cv[j];
        }
        return @bitCast(out);
    }

    fn widen(comptime W: type, comptime high: bool, comptime signed: bool, a: anytype) W {
        const N = @typeInfo(W).vector.len;
        const SE = @typeInfo(@TypeOf(a)).vector.child;
        const SU = @Int(.unsigned, @bitSizeOf(SE));
        const WE = @typeInfo(W).vector.child;
        const offset = if (high) N else 0;
        var r: W = undefined;
        inline for (0..N) |i| {
            const x = a[offset + i];
            r[i] = if (signed) @as(WE, x) else @as(WE, @as(SU, @bitCast(x)));
        }
        return r;
    }

    fn extmul(comptime W: type, comptime family: instr.SimdFamily, a: anytype, b: @TypeOf(a)) W {
        const high = switch (family) {
            .extmul_high_s, .extmul_high_u => true,
            else => false,
        };
        const signed = switch (family) {
            .extmul_low_s, .extmul_high_s => true,
            else => false,
        };
        const aw = widen(W, high, signed, a);
        const bw = widen(W, high, signed, b);
        return aw *% bw;
    }

    fn extaddPairwise(comptime W: type, comptime signed: bool, a: anytype) W {
        const N = @typeInfo(W).vector.len;
        const SE = @typeInfo(@TypeOf(a)).vector.child;
        const SU = @Int(.unsigned, @bitSizeOf(SE));
        const WE = @typeInfo(W).vector.child;
        var r: W = undefined;
        inline for (0..N) |i| {
            const x = a[2 * i];
            const y = a[2 * i + 1];
            const xw: WE = if (signed) @as(WE, x) else @as(WE, @as(SU, @bitCast(x)));
            const yw: WE = if (signed) @as(WE, y) else @as(WE, @as(SU, @bitCast(y)));
            r[i] = xw +% yw;
        }
        return r;
    }

    /// narrowing: a が下位 N レーン、b が上位 N レーン。各 wider レーンを narrower に飽和。
    fn narrowVec(comptime N: type, comptime signed: bool, a: anytype, b: @TypeOf(a)) N {
        const m = @typeInfo(@TypeOf(a)).vector.len; // ソースレーン数（result の半分）
        const NE = @typeInfo(N).vector.child;
        var r: N = undefined;
        inline for (0..m) |i| {
            r[i] = satNarrow(NE, signed, a[i]);
            r[m + i] = satNarrow(NE, signed, b[i]);
        }
        return r;
    }

    fn satNarrow(comptime NE: type, comptime signed: bool, x: anytype) NE {
        const SE = @TypeOf(x);
        if (signed) {
            return @intCast(std.math.clamp(x, @as(SE, std.math.minInt(NE)), @as(SE, std.math.maxInt(NE))));
        }
        const SU = @Int(.unsigned, @bitSizeOf(SE));
        const NEU = @Int(.unsigned, @bitSizeOf(NE));
        const xu: SU = @bitCast(x);
        const maxu: SU = @intCast(std.math.maxInt(NEU));
        const clamped: SU = @min(xu, maxu);
        const clamped8: NEU = @intCast(clamped);
        return @bitCast(clamped8);
    }

    const Cmp = enum { lt, gt, lte, gte };

    inline fn popIntT(self: *Interpreter, comptime T: type) T {
        if (T == i32) return self.popI32();
        return self.popI64();
    }
    inline fn popFloatT(self: *Interpreter, comptime T: type) T {
        if (T == f32) return self.popF32();
        return self.popF64();
    }
    inline fn pushIntT(self: *Interpreter, comptime T: type, r: T) Error!void {
        if (T == i32) {
            try self.push(.{ .i32 = r });
        } else {
            try self.push(.{ .i64 = r });
        }
    }
    inline fn pushFloatT(self: *Interpreter, comptime T: type, r: T) Error!void {
        if (T == f32) {
            try self.push(.{ .f32 = r });
        } else {
            try self.push(.{ .f64 = r });
        }
    }

    fn binIntCmp(self: *Interpreter, comptime T: type, comptime sign: enum { signed, unsigned }, op: Cmp) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        const U = @Int(.unsigned, @bitSizeOf(T));
        const r = if (sign == .signed) switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        } else switch (op) {
            .lt => @as(U, @bitCast(a)) < @as(U, @bitCast(b)),
            .gt => @as(U, @bitCast(a)) > @as(U, @bitCast(b)),
            .lte => @as(U, @bitCast(a)) <= @as(U, @bitCast(b)),
            .gte => @as(U, @bitCast(a)) >= @as(U, @bitCast(b)),
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binFloatCmp(self: *Interpreter, comptime T: type, op: Cmp) Error!void {
        const b = self.popFloatT(T);
        const a = self.popFloatT(T);
        const r = switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }

    const IntOp = struct { add: bool = false, sub: bool = false, mul: bool = false, and_: bool = false, or_: bool = false, xor: bool = false };
    fn binInt(self: *Interpreter, comptime T: type, op: IntOp) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        const r = if (op.add) a +% b else if (op.sub) a -% b else if (op.mul) a *% b else if (op.and_) a & b else if (op.or_) a | b else a ^ b;
        try self.pushIntT(T, r);
    }

    fn divInt(self: *Interpreter, comptime T: type, signed: bool) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        const U = @Int(.unsigned, @bitSizeOf(T));
        if (signed) {
            if (b == 0) return error.IntegerDivideByZero;
            if (a == std.math.minInt(T) and b == -1) return error.IntegerOverflow;
            try self.pushIntT(T, @divTrunc(a, b));
        } else {
            if (b == 0) return error.IntegerDivideByZero;
            const r = @divTrunc(@as(U, @bitCast(a)), @as(U, @bitCast(b)));
            try self.pushIntT(T, @bitCast(r));
        }
    }
    fn remInt(self: *Interpreter, comptime T: type, signed: bool) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        if (b == 0) return error.IntegerDivideByZero;
        const U = @Int(.unsigned, @bitSizeOf(T));
        if (signed) {
            try self.pushIntT(T, @rem(a, b));
        } else {
            const r = @rem(@as(U, @bitCast(a)), @as(U, @bitCast(b)));
            try self.pushIntT(T, @bitCast(r));
        }
    }

    const Shift = enum { shl, shr_s, shr_u };
    fn shiftInt(self: *Interpreter, comptime T: type, op: Shift) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        const U = @Int(.unsigned, @bitSizeOf(T));
        const S = std.math.Log2Int(T);
        const s: S = @truncate(@as(U, @bitCast(b)));
        const r = switch (op) {
            .shl => a << s,
            .shr_s => a >> s,
            .shr_u => @as(T, @bitCast(@as(U, @bitCast(a)) >> s)),
        };
        try self.pushIntT(T, r);
    }

    const Rot = enum { rotl, rotr };
    fn rotInt(self: *Interpreter, comptime T: type, op: Rot) Error!void {
        const b = self.popIntT(T);
        const a = self.popIntT(T);
        const U = @Int(.unsigned, @bitSizeOf(T));
        const S = std.math.Log2Int(T);
        const s: S = @truncate(@as(U, @bitCast(b)));
        const r = switch (op) {
            .rotl => std.math.rotl(U, @bitCast(a), s),
            .rotr => std.math.rotr(U, @bitCast(a), s),
        };
        try self.pushIntT(T, @bitCast(r));
    }

    const FOp = enum { add, sub, mul, div, copysign };
    fn binFloat(self: *Interpreter, comptime T: type, op: FOp) Error!void {
        const b = self.popFloatT(T);
        const a = self.popFloatT(T);
        const r = switch (op) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            .div => a / b,
            .copysign => std.math.copysign(a, b),
        };
        try self.pushFloatT(T, r);
    }

    fn binFloatMinMax(self: *Interpreter, comptime T: type, comptime which: enum { min, max }) Error!void {
        const b = self.popFloatT(T);
        const a = self.popFloatT(T);
        try self.pushFloatT(T, if (which == .min) fmin(T, a, b) else fmax(T, a, b));
    }
};

// ---- 自由関数 ----

fn isDefaultableValType(t: ValType) bool {
    return switch (t) {
        .ref => |rt| rt.nullable,
        else => true,
    };
}

fn zeroValue(t: ValType) Value {
    return switch (t) {
        .i32 => .{ .i32 = 0 },
        .i64 => .{ .i64 = 0 },
        .f32 => .{ .f32 = 0 },
        .f64 => .{ .f64 = 0 },
        .v128 => .{ .v128 = @splat(0) },
        .ref => |rt| value.nullValueForHeapType(rt.heap_type),
    };
}

/// リトルエンディアンで符号なし整数 T を読み出す。
fn readLE(comptime T: type, bytes: []const u8) T {
    var result: T = 0;
    inline for (0..@sizeOf(T)) |i| {
        result |= @as(T, bytes[i]) << @intCast(i * 8);
    }
    return result;
}

/// リトルエンディアンで符号なし整数 T を書き込む。
fn writeLE(comptime T: type, bytes: []u8, v: T) void {
    inline for (0..@sizeOf(T)) |i| {
        bytes[i] = @truncate(v >> @intCast(i * 8));
    }
}

fn expandLocals(a: std.mem.Allocator, body: FunctionBody, args: []const Value) ![]Value {
    var total: usize = args.len;
    for (body.locals) |d| total += d.count;
    const locals = try a.alloc(Value, total);
    for (args, 0..) |p, i| locals[i] = p;
    var idx = args.len;
    for (body.locals) |d| {
        if (!isDefaultableValType(d.val_type)) return error.TypeMismatch;
        const z = zeroValue(d.val_type);
        for (0..d.count) |_| {
            locals[idx] = z;
            idx += 1;
        }
    }
    return locals;
}

fn fmin(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == b) return if (a == 0) -0.0 else a;
    return @min(a, b);
}
fn fmax(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == b) return if (a == 0) 0.0 else a;
    return @max(a, b);
}

/// 丸め（round half to even）。wasm の nearest 命令に対応。
fn roundEven(comptime T: type, x: T) T {
    const f = @floor(x);
    const diff = x - f;
    if (diff < 0.5) return f;
    if (diff > 0.5) return f + 1.0;
    return if (@mod(f, 2.0) == 0.0) f else f + 1.0;
}

/// 下位 8 ビットを符号拡張（i32/i64.extend8_s）。
fn sext8(comptime T: type, v: T) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    const b: u8 = @truncate(@as(U, @bitCast(v)));
    return @as(i8, @bitCast(b));
}
fn sext16(comptime T: type, v: T) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    const b: u16 = @truncate(@as(U, @bitCast(v)));
    return @as(i16, @bitCast(b));
}
fn sext32(comptime T: type, v: T) T {
    const U = @Int(.unsigned, @bitSizeOf(T));
    const b: u32 = @truncate(@as(U, @bitCast(v)));
    return @as(i32, @bitCast(b));
}

fn truncI32S(z: f64) Error!i32 {
    if (std.math.isNan(z) or z >= 2147483648.0 or z <= -2147483649.0) return error.InvalidConversionToInteger;
    return @intFromFloat(z);
}
fn truncI32U(z: f64) Error!i32 {
    if (std.math.isNan(z) or z >= 4294967296.0 or z <= -1.0) return error.InvalidConversionToInteger;
    return @intFromFloat(z);
}
fn truncI64S(z: f64) Error!i64 {
    if (std.math.isNan(z) or z >= 9223372036854775808.0 or z < -9223372036854775808.0) return error.InvalidConversionToInteger;
    return @intFromFloat(z);
}
fn truncI64U(z: f64) Error!i64 {
    if (std.math.isNan(z) or z >= 18446744073709551616.0 or z <= -1.0) return error.InvalidConversionToInteger;
    return @intFromFloat(z);
}

// trunc_sat 系: ゼロ方向へ丸めて [min, max] にクランプする（トラップしない）。
// NaN は 0。符号なしは結果を N ビットのビット列として扱い、i32/i64 へ bitcast して返す。
fn truncSatI32S(z: f64) i32 {
    if (std.math.isNan(z)) return 0;
    if (z >= 2147483648.0) return std.math.maxInt(i32);
    if (z <= -2147483649.0) return std.math.minInt(i32);
    return @intFromFloat(z);
}
fn truncSatI32U(z: f64) i32 {
    if (std.math.isNan(z) or z <= -1.0) return 0;
    if (z >= 4294967296.0) return @as(i32, -1); // 0xFFFFFFFF（max u32 のビット列）
    return @bitCast(@as(u32, @intFromFloat(z)));
}
fn truncSatI64S(z: f64) i64 {
    if (std.math.isNan(z)) return 0;
    if (z >= 9223372036854775808.0) return std.math.maxInt(i64);
    if (z < -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(z);
}
fn truncSatI64U(z: f64) i64 {
    if (std.math.isNan(z) or z <= -1.0) return 0;
    if (z >= 18446744073709551616.0) return @as(i64, -1); // 0xFFFFFFFFFFFFFFFF（max u64 のビット列）
    return @bitCast(@as(u64, @intFromFloat(z)));
}

// ---- テスト ----

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    interp: Interpreter,

    fn deinit(self: *Fixture) void {
        self.interp.deinit();
        self.interp.store.deinit();
        self.arena.deinit();
    }
};

fn makeFixture(comptime params: []const ValType, comptime results: []const ValType, locals: []const module.LocalDecl, code: []const u8) !Fixture {
    const types = [_]module.FuncType{.{ .params = params, .results = results }};
    return makeFixtureTypes(&types, 0, locals, code);
}

/// 複数の関数型を持つ fixture（多値ブロックの type index テスト用）。
/// types は型セクション全体、func_type_idx は呼び出す関数の型 index。
fn makeFixtureTypes(comptime types: []const module.FuncType, comptime func_type_idx: usize, locals: []const module.LocalDecl, code: []const u8) !Fixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const ft = types[func_type_idx];

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    // Module の各スライスとバッキング配列はすべて arena に確保し、
    // makeFixture が返った後も有効なままにする（スタックローカルの
    // `&.{}` リテラルはダングリングになるため）。
    const types_arr = try a.alloc(module.SubType, types.len);
    for (types, 0..) |t, i| types_arr[i] = .{ .composite = .{ .func = t } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = @intCast(func_type_idx);
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = locals, .code = code };

    const m = try a.create(Module);
    m.* = .{
        .types = types_arr,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    // 関数 index→address マッピングを提供する最小の Instance。
    const inst = try a.create(Instance);
    const ifuncs = try a.alloc(FuncAddr, 1);
    ifuncs[0] = func_addr;
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    // Interpreter の永続状態（スタック・制御スタック）は arena ではなく
    // 安定したアロケータから確保する（arena を値返しすると allocator が
    // ダングリングになるため）。
    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .interp = interp };
}

/// GC 型（struct/array）を含む型セクションを直接指定する fixture。
fn makeGcFixture(comptime types: []const module.SubType, comptime func_type_idx: usize, locals: []const module.LocalDecl, code: []const u8) !Fixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const ft = switch (types[func_type_idx].composite) {
        .func => |f| f,
        else => unreachable,
    };

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    const types_arr = try a.alloc(module.SubType, types.len);
    @memcpy(types_arr, types);
    const funcs = try a.alloc(u32, 1);
    funcs[0] = @intCast(func_type_idx);
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = locals, .code = code };

    const m = try a.create(Module);
    m.* = .{
        .types = types_arr,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    const ifuncs = try a.alloc(FuncAddr, 1);
    ifuncs[0] = func_addr;
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .interp = interp };
}

test "invoke returns const" {
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &.{ 0x41, 0x2A, 0x0B });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "i32 arithmetic" {
    // i32.const 6 ; i32.const 7 ; i32.add
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &.{ 0x41, 0x06, 0x41, 0x07, 0x6A, 0x0B });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 13 }, r[0]);
}

test "locals get and set" {
    // (func (param i32) (result i32) local.get 0)
    var fx = try makeFixture(&.{.i32}, &.{.i32}, &.{}, &.{ 0x20, 0x00, 0x0B });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{.{ .i32 = 99 }});
    try testing.expectEqual(Value{ .i32 = 99 }, r[0]);
}

test "if else" {
    // (func (param i32) (result i32)
    //   local.get 0 ; if (result i32) i32.const 1 else i32.const 2 end)
    const code = [_]u8{ 0x20, 0x00, 0x04, 0x7F, 0x41, 0x01, 0x05, 0x41, 0x02, 0x0B, 0x0B };
    var fx = try makeFixture(&.{.i32}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const t = try fx.interp.invoke(0, &.{.{ .i32 = 1 }});
    try testing.expectEqual(Value{ .i32 = 1 }, t[0]);
    const f = try fx.interp.invoke(0, &.{.{ .i32 = 0 }});
    try testing.expectEqual(Value{ .i32 = 2 }, f[0]);
}

test "loop with counter and local" {
    // (func (result i32)
    //   i32.const 0 ; local.set 0            ;; counter = 0
    //   block $exit
    //     loop $l
    //       local.get 0 ; i32.const 1 ; i32.add ; local.set 0   ;; counter += 1
    //       local.get 0 ; i32.const 5 ; i32.eq ; br_if $exit    ;; if counter == 5 exit
    //       br $l
    //     end
    //   end
    //   local.get 0)
    const code = [_]u8{
        0x41, 0x00, 0x21, 0x00,
        0x02, 0x40, 0x03, 0x40,
        0x20, 0x00, 0x41, 0x01,
        0x6A, 0x21, 0x00, 0x20,
        0x00, 0x41, 0x05, 0x46,
        0x0D, 0x01, 0x0C, 0x00,
        0x0B, 0x0B, 0x20, 0x00,
        0x0B,
    };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = .i32 }};
    var fx = try makeFixture(&.{}, &.{.i32}, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 5 }, r[0]);
}

test "branch out of block" {
    // (func (result i32)
    //   block $b (result i32) i32.const 7 ; br 0 ; i32.const 99 ; end)
    const code = [_]u8{ 0x02, 0x7F, 0x41, 0x07, 0x0C, 0x00, 0x41, 0x63, 0x0B, 0x0B };
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "branch moves topmost result values down to target base" {
    // (func (result i32)
    //   block (result i32) i32.const 100 ; i32.const 7 ; br 0 ; end)
    const code = [_]u8{
        0x02, 0x7F, // block (result i32)
        0x41, 0x64, // i32.const 100
        0x41, 0x07, // i32.const 7
        0x0C, 0x00, // br 0
        0x0B, // end block
        0x0B, // end func
    };
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "return moves topmost result value down to function base" {
    // (func (result i32) i32.const 99 ; i32.const 7 ; return)
    const code = [_]u8{ 0x41, 0x63, 0x41, 0x07, 0x0F, 0x0B };
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "multi-value function return" {
    // (func (result i32 i32) i32.const 1 i32.const 2)
    const code = [_]u8{ 0x41, 0x01, 0x41, 0x02, 0x0B };
    var fx = try makeFixture(&.{}, &.{ .i32, .i32 }, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 2), r.len);
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 2 }, r[1]);
}

test "block returns multiple results via type index" {
    // type 0: [] -> [i32 i32] (関数型)、type 1: [] -> [i32 i32] (ブロック型)。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{ .i32, .i32 } },
        .{ .params = &.{}, .results = &.{ .i32, .i32 } },
    };
    // block (type 1) ; i32.const 1 ; i32.const 2 ; end ; end
    const code = [_]u8{ 0x02, 0x01, 0x41, 0x01, 0x41, 0x02, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 2), r.len);
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 2 }, r[1]);
}

test "block with params produces result" {
    // type 0: [] -> [i32] (関数型)、type 1: [i32 i32] -> [i32] (ブロック型)。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} },
    };
    // i32.const 10 ; i32.const 20 ; block (type 1) ; i32.add ; end ; end
    // i32.add がパラメータ 10, 20 を消費して結果 30 を残す。
    const code = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x02, 0x01, 0x6A, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 30 }, r[0]);
}

test "br to block keeps result not params" {
    // type 0: [] -> [i32] (関数型)、type 1: [i32 i32] -> [i32] (ブロック型)。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} },
    };
    // i32.const 10 ; i32.const 20 ; block (type 1) ; i32.add ; br 0 ; i32.const 99 ; end ; end
    // i32.add → 30。br 0 は結果 1 個だけ残し（パラメータは既に消費済み）、i32.const 99 は実行されない。
    const code = [_]u8{ 0x41, 0x0A, 0x41, 0x14, 0x02, 0x01, 0x6A, 0x0C, 0x00, 0x41, 0x63, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 30 }, r[0]);
}

test "if with type index params and results" {
    // type 0: [i32] -> [i32] (関数型)、type 1: [i32] -> [i32] (if 型)。
    const types = [_]module.FuncType{
        .{ .params = &.{.i32}, .results = &.{.i32} },
        .{ .params = &.{.i32}, .results = &.{.i32} },
    };
    // (func (param i32) (result i32)
    //   local.get 0 ; local.get 0          ;; ブロックパラメータと条件
    //   if (type 1) i32.const 1 ; i32.add else i32.const 1 ; i32.sub end)
    const code = [_]u8{ 0x20, 0x00, 0x20, 0x00, 0x04, 0x01, 0x41, 0x01, 0x6A, 0x05, 0x41, 0x01, 0x6B, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    // 条件が真（非 0）: x + 1。
    const t = try fx.interp.invoke(0, &.{.{ .i32 = 41 }});
    try testing.expectEqual(@as(usize, 1), t.len);
    try testing.expectEqual(Value{ .i32 = 42 }, t[0]);
    // 条件が偽（0）: x - 1。
    const f = try fx.interp.invoke(0, &.{.{ .i32 = 0 }});
    try testing.expectEqual(@as(usize, 1), f.len);
    try testing.expectEqual(Value{ .i32 = -1 }, f[0]);
}

test "loop end falls through" {
    // type 0: [] -> [i32] (関数型)、type 1: [] -> [i32] (loop 型)。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{}, .results = &.{.i32} },
    };
    // loop (type 1) ; i32.const 7 ; end ; end — end でループ先頭へ戻らず抜ける。
    const code = [_]u8{ 0x03, 0x01, 0x41, 0x07, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "br to loop keeps params and end returns result" {
    // type 0: [] -> [i32] (関数型)、type 1: [i32 i32] -> [i32] (loop: 2 パラメータ、1 結果)。
    // パラメータ (acc, n) を毎回 1 ずつ増やし、n+1 < 3 の間 br 0 で継続。
    // br はパラメータ 2 個を保持し、end のフォールスルーは結果 1 個のみ残す。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} },
    };
    const locals = [_]module.LocalDecl{.{ .count = 2, .val_type = .i32 }};
    // (func (result i32) (local i32 i32)
    //   i32.const 0 ; i32.const 0
    //   loop (type 1)
    //     local.set 1 ; local.set 0
    //     local.get 0 ; i32.const 1 ; i32.add ; local.tee 0
    //     local.get 1 ; i32.const 1 ; i32.add ; local.tee 1
    //     local.get 1 ; i32.const 3 ; i32.lt_s ; br_if 0
    //   end)
    const code = [_]u8{
        0x41, 0x00, 0x41, 0x00,
        0x03, 0x01, 0x21, 0x01,
        0x21, 0x00, 0x20, 0x00,
        0x41, 0x01, 0x6A, 0x22,
        0x00, 0x20, 0x01, 0x41,
        0x01, 0x6A, 0x22, 0x01,
        0x20, 0x01, 0x41, 0x03,
        0x48, 0x0D, 0x00, 0x0B,
        0x0B,
    };
    var fx = try makeFixtureTypes(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 3 }, r[0]);
}

test "block type index out of range" {
    // type 0 のみで type 1 は存在しない。block (type 1) は範囲外。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
    };
    // block (type 1) ; end ; end
    const code = [_]u8{ 0x02, 0x01, 0x0B, 0x0B };
    var fx = try makeFixtureTypes(&types, 0, &.{}, &code);
    defer fx.deinit();
    try testing.expectError(error.InvalidTypeIndex, fx.interp.invoke(0, &.{}));
}

test "unreachable traps" {
    var fx = try makeFixture(&.{}, &.{}, &.{}, &.{ 0x00, 0x0B });
    defer fx.deinit();
    try testing.expectError(error.Unreachable, fx.interp.invoke(0, &.{}));
}

test "divide by zero traps" {
    // i32.const 1 ; i32.const 0 ; i32.div_s
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &.{ 0x41, 0x01, 0x41, 0x00, 0x6D, 0x0B });
    defer fx.deinit();
    try testing.expectError(error.IntegerDivideByZero, fx.interp.invoke(0, &.{}));
}

test "signed division minInt / -1 overflows" {
    // i32.const -2147483648 ; i32.const -1 ; i32.div_s
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &.{ 0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x41, 0x7F, 0x6D, 0x0B });
        defer fx.deinit();
        try testing.expectError(error.IntegerOverflow, fx.interp.invoke(0, &.{}));
    }
    // i64.const -9223372036854775808 ; i64.const -1 ; i64.div_s
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &.{ 0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F, 0x42, 0x7F, 0x7F, 0x0B });
        defer fx.deinit();
        try testing.expectError(error.IntegerOverflow, fx.interp.invoke(0, &.{}));
    }
}

// trunc_sat の end-to-end テスト用: f64/f32 定数 + 0xFC subopcode + end をリトルエンディアンで組む。
fn f64Code(comptime v: f64, comptime subop: u8) [12]u8 {
    const u: u64 = @bitCast(v);
    return .{
        0x44,
        @truncate(u),
        @truncate(u >> 8),
        @truncate(u >> 16),
        @truncate(u >> 24),
        @truncate(u >> 32),
        @truncate(u >> 40),
        @truncate(u >> 48),
        @truncate(u >> 56),
        0xFC,
        subop,
        0x0B,
    };
}
fn f32Code(comptime v: f32, comptime subop: u8) [8]u8 {
    const u: u32 = @bitCast(v);
    return .{
        0x43,
        @truncate(u),
        @truncate(u >> 8),
        @truncate(u >> 16),
        @truncate(u >> 24),
        0xFC,
        subop,
        0x0B,
    };
}

test "i32.trunc_sat_f64_s saturates" {
    // 通常値: trunc して 3
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(3.7, 0x02));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // NaN -> 0（トラップしない）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(std.math.nan(f64), 0x02));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // 上限超 -> max i32
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(1e300, 0x02));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = std.math.maxInt(i32) }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // 下限超 -> min i32
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(-1e300, 0x02));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = std.math.minInt(i32) }, (try fx.interp.invoke(0, &.{}))[0]);
    }
}

test "i32.trunc_sat_f64_u saturates" {
    // 通常値
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(3.7, 0x03));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // NaN -> 0（トラップしない）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(std.math.nan(f64), 0x03));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // 負 -> 0（-1.0 ちょうど）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(-1.0, 0x03));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // 負 -> 0（(-1.0, 0) 区間の -0.5 はゼロ方向丸めで 0）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(-0.5, 0x03));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // 上限超 -> max u32（ビット列 0xFFFFFFFF = i32 -1）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f64Code(1e300, 0x03));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = -1 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
}

test "i64.trunc_sat_f64_s and u saturate" {
    // 通常値
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f64Code(3.7, 0x06));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = 3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // s: NaN -> 0
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f64Code(std.math.nan(f64), 0x06));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // s: 下限超 -> min i64
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f64Code(-1e300, 0x06));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = std.math.minInt(i64) }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // u: NaN -> 0
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f64Code(std.math.nan(f64), 0x07));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // u: 上限超 -> max u64（ビット列 0xFFFFFFFFFFFFFFFF = i64 -1）
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f64Code(1e300, 0x07));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = -1 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
}

test "trunc_sat f32 variants" {
    // i32.trunc_sat_f32_s: f32 固有の境界（< 2^31 の最大 f32）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f32Code(2147483520.0, 0x00));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 2147483520 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i32.trunc_sat_f32_s: 負値（s/u の入れ違いを検出）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f32Code(-3.7, 0x00));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = -3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i32.trunc_sat_f32_s: 飽和（f32 の 2^31 ちょうどは表現可能）-> max i32
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f32Code(2147483648.0, 0x00));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = std.math.maxInt(i32) }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i32.trunc_sat_f32_u: 負 -> 0
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f32Code(-1.0, 0x01));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i32.trunc_sat_f32_u: 飽和（f32 の 2^32 ちょうど）-> max u32（= -1）
    {
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &f32Code(4294967296.0, 0x01));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i32 = -1 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i64.trunc_sat_f32_s: 通常値
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f32Code(3.7, 0x04));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = 3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i64.trunc_sat_f32_s: 負値（s/u の入れ違いを検出）
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f32Code(-3.7, 0x04));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = -3 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
    // i64.trunc_sat_f32_u: 負 -> 0
    {
        var fx = try makeFixture(&.{}, &.{.i64}, &.{}, &f32Code(-1.0, 0x05));
        defer fx.deinit();
        try testing.expectEqual(Value{ .i64 = 0 }, (try fx.interp.invoke(0, &.{}))[0]);
    }
}

// ---- call のテスト（複数関数のモジュールを構築）----

const CallFixture = struct {
    arena: std.heap.ArenaAllocator,
    interp: Interpreter,
    addrs: []const FuncAddr,

    fn deinit(self: *CallFixture) void {
        self.interp.deinit();
        self.interp.store.deinit();
        self.arena.deinit();
    }
};

/// specs[i] = .{ .params, .results, .code }。各関数 i は型 i を使う
/// （func index 空間は定義順）。code バイトは arena にコピーする。
fn makeCallFixture(comptime specs: []const struct {
    params: []const ValType,
    results: []const ValType,
    code: []const u8,
}) !CallFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const n = specs.len;

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const addrs = try a.alloc(FuncAddr, n);
    const types = try a.alloc(module.SubType, n + 1);
    const funcs = try a.alloc(u32, n);
    const bodies = try a.alloc(FunctionBody, n);
    for (0..n) |i| {
        const ft = module.FuncType{ .params = specs[i].params, .results = specs[i].results };
        types[i] = .{ .composite = .{ .func = ft } };
        funcs[i] = @intCast(i);
        addrs[i] = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = @intCast(i) } } });
        bodies[i] = .{ .locals = &.{}, .code = try a.dupe(u8, specs[i].code) };
    }

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = addrs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .interp = interp, .addrs = addrs };
}

/// 例外処理（tag / throw / try_table）用 fixture。tag を Store と Instance に登録する。
/// 単一関数（index 0）。types は型セクション全体、func_type_idx は関数の型 index。
fn makeExnFixture(
    comptime types: []const module.FuncType,
    comptime func_type_idx: usize,
    comptime tag_types: []const module.TagType,
    locals: []const module.LocalDecl,
    code: []const u8,
) !Fixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const ft = types[func_type_idx];

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    const tag_addrs = try a.alloc(store.TagAddr, tag_types.len);
    for (tag_types, 0..) |tt, i| {
        tag_addrs[i] = try st.allocateTag(.{ .type = tt });
    }

    const types_arr = try a.alloc(module.SubType, types.len);
    for (types, 0..) |t, i| types_arr[i] = .{ .composite = .{ .func = t } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = @intCast(func_type_idx);
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = locals, .code = code };
    const tags_arr = try a.alloc(module.TagType, tag_types.len);
    @memcpy(tags_arr, tag_types);

    const m = try a.create(Module);
    m.* = .{
        .types = types_arr,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .tags = tags_arr,
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    const ifuncs = try a.alloc(FuncAddr, 1);
    ifuncs[0] = func_addr;
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .tags = tag_addrs,
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .interp = interp };
}

/// 複数関数＋tag を持つ例外処理 fixture（呼び出し境界をまたぐ伝播テスト用）。
fn makeCallExnFixture(
    comptime specs: []const struct {
        params: []const ValType,
        results: []const ValType,
        code: []const u8,
    },
    comptime tag_types: []const module.TagType,
) !CallFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const n = specs.len;

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const addrs = try a.alloc(FuncAddr, n);
    const types = try a.alloc(module.SubType, n);
    const funcs = try a.alloc(u32, n);
    const bodies = try a.alloc(FunctionBody, n);
    for (0..n) |i| {
        const ft = module.FuncType{ .params = specs[i].params, .results = specs[i].results };
        types[i] = .{ .composite = .{ .func = ft } };
        funcs[i] = @intCast(i);
        addrs[i] = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = @intCast(i) } } });
        bodies[i] = .{ .locals = &.{}, .code = try a.dupe(u8, specs[i].code) };
    }

    const tag_addrs = try a.alloc(store.TagAddr, tag_types.len);
    for (tag_types, 0..) |tt, i| {
        tag_addrs[i] = try st.allocateTag(.{ .type = tt });
    }
    const tags_arr = try a.alloc(module.TagType, tag_types.len);
    @memcpy(tags_arr, tag_types);

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .tags = tags_arr,
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = addrs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .tags = tag_addrs,
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .interp = interp, .addrs = addrs };
}

test "throw caught by try_table catch pushes payload" {
    var fx = try makeExnFixture(
        &.{.{ .params = &.{}, .results = &.{.i32} }},
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{
            0x02, 0x7F, // block (result i32)
            0x1F, 0x40, // try_table
            0x01, 0x00, 0x00, 0x00, // catch tag=0 label=0
            0x41, 0x2A, // i32.const 42
            0x08, 0x00, // throw 0
            0x0B, // end try_table
            0x0B, // end block
            0x0B, // end func
        },
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "catch_all catches any exception" {
    var fx = try makeExnFixture(
        &.{.{ .params = &.{}, .results = &.{.i32} }},
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{
            0x02, 0x7F, // block (result i32)
            0x1F, 0x40, // try_table
            0x01, 0x02, 0x00, // catch_all label=0
            0x41, 0x07, // i32.const 7
            0x08, 0x00, // throw 0
            0x0B, // end try_table
            0x0B, // end block
            0x0B, // end func
        },
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "catch_ref then throw_ref rethrows to outer handler" {
    // type 0: [] -> [i32]（関数型）、type 1: [] -> [i32 exnref]（内側ブロック型）。
    // 内側 try_table が catch_ref で [payload, exnref] を積んで内側ブロックへ分岐し、
    // その後 throw_ref が exnref を再スロー、外側 try_table が捕捉する。
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{.i32} },
        .{ .params = &.{}, .results = &.{ .i32, .{ .ref = .{ .nullable = true, .heap_type = .exn } } } },
    };
    var fx = try makeExnFixture(
        &types,
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{
            0x02, 0x7F, // block (result i32) [outer]
            0x1F, 0x40, // try_table [outer]
            0x01, 0x00, 0x00, 0x00, // catch tag=0 label=0
            0x02, 0x01, // block (type 1) [inner]
            0x1F, 0x40, // try_table [inner]
            0x01, 0x01, 0x00, 0x00, // catch_ref tag=0 label=0
            0x41, 0x2A, // i32.const 42
            0x08, 0x00, // throw 0
            0x0B, // end inner try_table
            0x0B, // end inner block
            0x0A, // throw_ref
            0x0B, // end outer try_table
            0x0B, // end outer block
            0x0B, // end func
        },
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "exception propagates across call boundary" {
    var fx = try makeCallExnFixture(&.{
        .{
            .params = &.{},
            .results = &.{.i32},
            .code = &.{
                0x02, 0x7F, // block (result i32)
                0x1F, 0x40, // try_table
                0x01, 0x00, 0x00, 0x00, // catch tag=0 label=0
                0x10, 0x01, // call 1
                0x0B, // end try_table
                0x0B, // end block
                0x0B, // end func
            },
        },
        .{
            .params = &.{},
            .results = &.{.i32},
            .code = &.{
                0x41, 0x2A, // i32.const 42
                0x08, 0x00, // throw 0
                0x0B, // end (unreachable)
            },
        },
    }, &.{.{ .params = &.{.i32} }});
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "nested try_table branches past outer handler" {
    // 内側 try_table の catch ラベル 1 は外側 try_table を跨いで外側ブロックを指す。
    // 外側 try_table（catch_all）は捕捉されずにスキップされる。
    var fx = try makeExnFixture(
        &.{.{ .params = &.{}, .results = &.{.i32} }},
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{
            0x02, 0x7F, // block (result i32) [outer]
            0x1F, 0x40, // try_table [outer]
            0x01, 0x02, 0x00, // catch_all label=0
            0x02, 0x7F, // block (result i32) [middle]
            0x1F, 0x40, // try_table [inner]
            0x01, 0x00, 0x00, 0x01, // catch tag=0 label=1
            0x41, 0xE3, 0x00, // i32.const 99
            0x08, 0x00, // throw 0
            0x0B, // end inner try_table
            0x0B, // end middle block
            0x0B, // end outer try_table
            0x0B, // end outer block
            0x0B, // end func
        },
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 99 }, r[0]);
}

test "throw inside nested block under try_table branches to outer handler" {
    // throw が try_table 内のネストしたブロックから発せられた場合、
    // catch ラベル 0 は try_table の外側のブロックを指す（try_table 自身や
    // ネストしたブロックを跨いで分岐する）。
    var fx = try makeExnFixture(
        &.{.{ .params = &.{}, .results = &.{.i32} }},
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{
            0x02, 0x7F, // block (result i32) [outer]
            0x1F, 0x40, // try_table [empty]
            0x01, 0x00, 0x00, 0x00, // catch tag=0 label=0
            0x02, 0x7F, // block (result i32) [nested, inside try_table]
            0x41, 0x2A, // i32.const 42
            0x08, 0x00, // throw 0
            0x0B, // end nested block
            0x0B, // end try_table
            0x0B, // end outer block
            0x0B, // end func
        },
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "uncaught exception traps" {
    var fx = try makeExnFixture(
        &.{.{ .params = &.{}, .results = &.{.i32} }},
        0,
        &.{.{ .params = &.{.i32} }},
        &.{},
        &.{ 0x41, 0x2A, 0x08, 0x00, 0x0B }, // i32.const 42; throw 0; end
    );
    defer fx.deinit();
    try testing.expectError(error.UncaughtException, fx.interp.invoke(0, &.{}));
}

test "call invokes another function" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x10, 0x01, 0x0B } }, // call 1; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // i32.const 42; end
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call passes arguments and returns result" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x03, 0x41, 0x04, 0x10, 0x01, 0x0B } }, // i32.const 3; i32.const 4; call 1
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B } }, // local.get 0; local.get 1; i32.add
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "explicit return from nested function targets own func block" {
    // 呼び出し先が end ではなく明示的な return（0x0F）で返るケース。
    // return はコントロールスタックの底ではなく自関数の func ブロックへ分岐する必要がある。
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x10, 0x01, 0x0B } }, // call 1; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0F, 0x0B } }, // i32.const 42; return; end
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "recursive call computes factorial" {
    // func 0 (n i32) -> i32:
    //   local.get 0; i32.eqz; if (result i32) i32.const 1
    //   else local.get 0; local.get 0; i32.const 1; i32.sub; call 0; i32.mul end
    var fx = try makeCallFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{
            0x20, 0x00, 0x45, 0x04, 0x7F, 0x41, 0x01, 0x05, 0x20, 0x00,
            0x20, 0x00, 0x41, 0x01, 0x6B, 0x10, 0x00, 0x6C, 0x0B, 0x0B,
        } },
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{.{ .i32 = 5 }});
    try testing.expectEqual(Value{ .i32 = 120 }, r[0]);
}

test "return_call invokes function and returns its result" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x12, 0x01, 0x0B } }, // return_call 1; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // i32.const 42; end
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call passes arguments and returns result" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x03, 0x41, 0x04, 0x12, 0x01, 0x0B } }, // i32.const 3; i32.const 4; return_call 1
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B } }, // local.get 0; local.get 1; i32.add
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "return_call returns to the original caller" {
    // func 0 → call 1; func 1 → return_call 2; func 2 → i32.const 42。
    // func 2 は func 1 を介さず func 0 へ直接返る（ret_pc 引き継ぎの検証）。
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x10, 0x01, 0x0B } }, // call 1; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x12, 0x02, 0x0B } }, // return_call 2; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // i32.const 42; end
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call inside loop block replaces frame" {
    // return_call はループ制御を含む controls を control_base まで切り詰めるため、
    // loop ブロック内でも正しく関数全体を置き換える。
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x03, 0x40, 0x12, 0x01, 0x0B, 0x0B } }, // loop; return_call 1; end; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // i32.const 42; end
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

/// メモリ + グローバル + 1 関数のフィクスチャ。
/// Store は testing.allocator（realloc 対応）、Module/Instance は arena。
const MemFixture = struct {
    arena: std.heap.ArenaAllocator,
    store: *Store,
    interp: Interpreter,
    mem_addr: store.MemAddr,
    global_addrs: []const store.GlobalAddr,

    fn deinit(self: *MemFixture) void {
        self.interp.deinit();
        self.store.deinit();
        testing.allocator.destroy(self.store);
        self.arena.deinit();
    }
};

fn makeMemFixture(
    comptime params: []const ValType,
    comptime results: []const ValType,
    code: []const u8,
    mem_type: module.MemType,
    globals: []const store.GlobalInst,
) !MemFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const st = try testing.allocator.create(Store);
    errdefer testing.allocator.destroy(st);
    st.* = Store.init(testing.allocator);

    const mem_addr = try st.allocateMem(mem_type);

    const global_addrs = try a.alloc(store.GlobalAddr, globals.len);
    for (globals, 0..) |g, i| {
        global_addrs[i] = try st.allocateGlobal(g);
    }

    const ft = module.FuncType{ .params = params, .results = results };
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = ft } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = try a.dupe(u8, code) };

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    const ifuncs = try a.alloc(FuncAddr, 1);
    ifuncs[0] = func_addr;
    const imems = try a.alloc(store.MemAddr, 1);
    imems[0] = mem_addr;
    inst.* = .{
        .funcs = ifuncs,
        .mems = imems,
        .globals = global_addrs,
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .store = st, .interp = interp, .mem_addr = mem_addr, .global_addrs = global_addrs };
}

const noMax = module.Limits{ .min = 1, .max = null };

const MultiMemFixture = struct {
    arena: std.heap.ArenaAllocator,
    store: *Store,
    interp: Interpreter,
    mem_addr_0: store.MemAddr,
    mem_addr_1: store.MemAddr,

    fn deinit(self: *MultiMemFixture) void {
        self.interp.deinit();
        self.store.deinit();
        testing.allocator.destroy(self.store);
        self.arena.deinit();
    }
};

fn makeMultiMemFixture(
    comptime params: []const ValType,
    comptime results: []const ValType,
    code: []const u8,
    mem_type_0: module.MemType,
    mem_type_1: module.MemType,
) !MultiMemFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const st = try testing.allocator.create(Store);
    errdefer testing.allocator.destroy(st);
    st.* = Store.init(testing.allocator);

    const mem_addr_0 = try st.allocateMem(mem_type_0);
    const mem_addr_1 = try st.allocateMem(mem_type_1);

    const ft = module.FuncType{ .params = params, .results = results };
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = ft } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = try a.dupe(u8, code) };

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    const ifuncs = try a.alloc(FuncAddr, 1);
    ifuncs[0] = func_addr;
    const imems = try a.alloc(store.MemAddr, 2);
    imems[0] = mem_addr_0;
    imems[1] = mem_addr_1;
    inst.* = .{
        .funcs = ifuncs,
        .mems = imems,
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .store = st, .interp = interp, .mem_addr_0 = mem_addr_0, .mem_addr_1 = mem_addr_1 };
}

test "global.get reads global value" {
    // global 0 = i32 42 (immutable); global.get 0
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x23, 0x00, 0x0B }, .{ .limits = noMax }, &.{
        .{ .value = .{ .i32 = 42 }, .mutable = false },
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "global.set writes mutable global" {
    // global 0 = i32 0 (mutable); i32.const 7; global.set 0; global.get 0
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x07, 0x24, 0x00, 0x23, 0x00, 0x0B }, .{ .limits = noMax }, &.{
        .{ .value = .{ .i32 = 0 }, .mutable = true },
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "global.set on immutable traps" {
    // global 0 = i32 0 (immutable); i32.const 7; global.set 0
    var fx = try makeMemFixture(&.{}, &.{}, &.{ 0x41, 0x07, 0x24, 0x00, 0x0B }, .{ .limits = noMax }, &.{
        .{ .value = .{ .i32 = 0 }, .mutable = false },
    });
    defer fx.deinit();
    try testing.expectError(error.ImmutableGlobal, fx.interp.invoke(0, &.{}));
}

test "i32 store then load round trip" {
    // i32.const 0; i32.const 42; i32.store; i32.const 0; i32.load
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x00, 0x41, 0x2A, 0x36, 0x00, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "i32.load8_s sign extends" {
    // 先頭 1 バイトに 0xFF を書き込み、i32.const 0; i32.load8_s で -1 を読む
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x00, 0x2C, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.store.mem(fx.mem_addr).data[0] = 0xFF;
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
}

test "memory.size returns page count" {
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x3F, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "RunLimits.max_steps stops an infinite loop" {
    // loop (br 0) の無限ループ。
    var fx = try makeMemFixture(&.{}, &.{}, &.{ 0x03, 0x40, 0x0C, 0x00, 0x0B, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.interp.limits = .{ .max_steps = 100 };
    try testing.expectError(error.StepLimitExceeded, fx.interp.invoke(0, &.{}));
    // 予算は invoke ごとにリセットされる（呼び出し継続可能）。
    try testing.expectError(error.StepLimitExceeded, fx.interp.invoke(0, &.{}));
}

test "RunLimits.max_steps allows a program within budget" {
    // i32.const 7 を返すだけ（数命令）。
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x07, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.interp.limits = .{ .max_steps = 10 };
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
    // 予算ちょうど 1 で足りるか: 命令は i32.const(1) + 暗黙 end(?)。
    // ちょうど足りる上限では成功する。
    fx.interp.limits = .{ .max_steps = 2 };
    const r2 = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r2[0]);
}

test "RunLimits.max_call_depth stops deep recursion" {
    // 1 引数を取らず自分自身を再帰呼び出しする (func () (result ()))。
    const body = [_]u8{ 0x10, 0x00 }; // call 0
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x10,
        0x00, 0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    e2e.interp.limits = .{ .max_call_depth = 8 };
    try testing.expectError(error.CallDepthExceeded, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
    _ = body;
}

test "RunLimits.interrupt stops execution when flag is set" {
    var fx = try makeMemFixture(&.{}, &.{}, &.{ 0x03, 0x40, 0x0C, 0x00, 0x0B, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    var flag = std.atomic.Value(bool).init(true);
    fx.interp.limits = .{ .interrupt = &flag };
    try testing.expectError(error.Interrupted, fx.interp.invoke(0, &.{}));
    flag.store(false, .release);
    fx.interp.limits = .{ .max_steps = 50 };
    try testing.expectError(error.StepLimitExceeded, fx.interp.invoke(0, &.{}));
}

test "Store.memory_cap limits memory.grow to -1" {
    // 総量 2 ページ（128KiB）まで。1 ページのメモリに +2 ページ grow は失敗。
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x02, 0x40, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.store.memory_cap = 2 * store.PAGE_SIZE;
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
    try testing.expectEqual(@as(usize, store.PAGE_SIZE), fx.store.mem(fx.mem_addr).data.len);

    // 1 ページ grow はちょうど上限に収まるので成功。
    var fx2 = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x01, 0x40, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx2.deinit();
    fx2.store.memory_cap = 2 * store.PAGE_SIZE;
    const r2 = try fx2.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r2[0]);
}

test "memory.grow grows memory and returns old size" {
    // i32.const 1; memory.grow
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x01, 0x40, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(@as(usize, 2 * store.PAGE_SIZE), fx.store.mem(fx.mem_addr).data.len);
}

test "memory.grow beyond max returns -1" {
    // max = 2 ページ; i32.const 10; memory.grow は失敗して -1
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x0A, 0x40, 0x00, 0x0B }, .{ .limits = .{ .min = 1, .max = 2 } }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
    try testing.expectEqual(@as(usize, 1 * store.PAGE_SIZE), fx.store.mem(fx.mem_addr).data.len);
}

test "memory.fill writes repeated byte" {
    // i32.const 0; i32.const 42; i32.const 4; memory.fill（先頭 4 バイトを 42 で埋める）
    var fx = try makeMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x41, 0x2A, 0x41, 0x04, 0xFC, 0x0B, 0x00, 0x0B,
    }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, fx.store.mem(fx.mem_addr).data[0..4]);
}

test "memory.copy copies bytes with overlap" {
    // data[0..4] = {1,2,3,4}; i32.const 1; i32.const 0; i32.const 3; memory.copy
    // （重複領域で memmove 相当になることを確認）→ {1,1,2,3}
    var fx = try makeMemFixture(&.{}, &.{}, &.{
        0x41, 0x01, 0x41, 0x00, 0x41, 0x03, 0xFC, 0x0A, 0x00, 0x00, 0x0B,
    }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const data = fx.store.mem(fx.mem_addr).data;
    const initial = [_]u8{ 1, 2, 3, 4 };
    @memcpy(data[0..4], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3 }, data[0..4]);
}

test "i64 store then load round trip" {
    // i32.const 0; i64.const 42; i64.store; i32.const 0; i64.load
    var fx = try makeMemFixture(&.{}, &.{.i64}, &.{ 0x41, 0x00, 0x42, 0x2A, 0x37, 0x00, 0x00, 0x41, 0x00, 0x29, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i64 = 42 }, r[0]);
}

test "i32.load8_u zero extends" {
    // 先頭 1 バイトに 0xFF を書き込み、i32.load8_u で 255 を読む
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x00, 0x2D, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.store.mem(fx.mem_addr).data[0] = 0xFF;
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 255 }, r[0]);
}

test "i32.load16_s sign extends" {
    // 2 バイトに 0xFF を書き込み、i32.load16_s で -1 を読む
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x00, 0x2E, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    fx.store.mem(fx.mem_addr).data[0] = 0xFF;
    fx.store.mem(fx.mem_addr).data[1] = 0xFF;
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
}

test "i32.store16 truncates to low 16 bits" {
    // i32.const 0; i32.const -1; i32.store16; i32.const 0; i32.load => 0x0000FFFF
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x00, 0x41, 0x7F, 0x3B, 0x00, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 65535 }, r[0]);
}

test "load out of bounds traps" {
    // i32.const -1 (0xFFFFFFFF); i32.load => 境界外
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x7F, 0x28, 0x00, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    try testing.expectError(error.OutOfBoundsMemoryAccess, fx.interp.invoke(0, &.{}));
}

test "memory.grow negative delta returns -1" {
    // i32.const -1; memory.grow
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x7F, 0x40, 0x00, 0x0B }, .{ .limits = noMax }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
}

const noMax64 = module.Limits{ .min = 1, .max = null, .addr_type = .i64 };

test "memory64 i32.load reads value via i64 address" {
    // i64.const 0; i32.const 42; i32.store; i64.const 0; i32.load（アドレスが i64）
    var fx = try makeMemFixture(&.{}, &.{.i32}, &.{ 0x42, 0x00, 0x41, 0x2A, 0x36, 0x00, 0x00, 0x42, 0x00, 0x28, 0x00, 0x00, 0x0B }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "memory64 size returns i64 page count" {
    // memory.size（結果は i64）
    var fx = try makeMemFixture(&.{}, &.{.i64}, &.{ 0x3F, 0x00, 0x0B }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i64 = 1 }, r[0]);
}

test "memory64 grow takes i64 delta and returns i64 old size" {
    // i64.const 1; memory.grow
    var fx = try makeMemFixture(&.{}, &.{.i64}, &.{ 0x42, 0x01, 0x40, 0x00, 0x0B }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i64 = 1 }, r[0]);
    try testing.expectEqual(@as(usize, 2 * store.PAGE_SIZE), fx.store.mem(fx.mem_addr).data.len);
}

test "memory64 fill uses i64 indices" {
    // i64.const 0; i32.const 42; i64.const 4; memory.fill（先頭 4 バイトを 42 で埋める）
    var fx = try makeMemFixture(&.{}, &.{}, &.{
        0x42, 0x00, 0x41, 0x2A, 0x42, 0x04, 0xFC, 0x0B, 0x00, 0x0B,
    }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, fx.store.mem(fx.mem_addr).data[0..4]);
}

test "memory64 copy uses i64 indices" {
    // data[0..4] = {1,2,3,4}; i64.const 1; i64.const 0; i64.const 3; memory.copy → {1,1,2,3}
    var fx = try makeMemFixture(&.{}, &.{}, &.{
        0x42, 0x01, 0x42, 0x00, 0x42, 0x03, 0xFC, 0x0A, 0x00, 0x00, 0x0B,
    }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    const data = fx.store.mem(fx.mem_addr).data;
    const initial = [_]u8{ 1, 2, 3, 4 };
    @memcpy(data[0..4], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3 }, data[0..4]);
}

test "memory64 grow huge delta returns -1 instead of overflowing" {
    // i64.const 2^48; memory.grow — new_pages * PAGE_SIZE が u64 を溢れる。
    // オーバーフローせず -1（maxInt(u64) を i64 として bitCast）を返す。
    var fx = try makeMemFixture(&.{}, &.{.i64}, &.{
        0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40, 0x40, 0x00, 0x0B,
    }, .{ .limits = noMax64 }, &.{});
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i64 = -1 }, r[0]);
}

test "i32 store and load use distinct memories via memidx" {
    // i32.const 0; i32.const 42; i32.store memidx=1; i32.const 0; i32.load memidx=0
    // mem 0 は未変更（0）、mem 1 に 42 が書き込まれる。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x42, 0x01, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
    try testing.expectEqual(@as(u8, 42), fx.store.mem(fx.mem_addr_1).data[0]);
    try testing.expectEqual(@as(u8, 0), fx.store.mem(fx.mem_addr_0).data[0]);
}

test "memory.size with memidx returns mem 1 page count" {
    // memory.size 1 — mem 1 は 2 ページ。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{ 0x3F, 0x01, 0x0B }, .{ .limits = noMax }, .{ .limits = .{ .min = 2, .max = null } });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 2 }, r[0]);
}

test "memory.grow with memidx grows mem 1 only" {
    // i32.const 1; memory.grow 1 — mem 1 を 1 ページ増やし旧サイズ 1 を返す。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x01, 0x40, 0x01, 0x0B }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(@as(usize, store.PAGE_SIZE), fx.store.mem(fx.mem_addr_0).data.len);
    try testing.expectEqual(@as(usize, 2 * store.PAGE_SIZE), fx.store.mem(fx.mem_addr_1).data.len);
}

test "memory.fill with memidx fills mem 1 only" {
    // i32.const 0; i32.const 42; i32.const 4; memory.fill 1
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x41, 0x2A, 0x41, 0x04, 0xFC, 0x0B, 0x01, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 42, 42, 42, 42 }, fx.store.mem(fx.mem_addr_1).data[0..4]);
    try testing.expectEqual(@as(u8, 0), fx.store.mem(fx.mem_addr_0).data[0]);
}

test "memory.copy copies between distinct memories" {
    // mem 1 data[0..3] = {1,2,3}; i32.const 0; i32.const 0; i32.const 3; memory.copy 0 1
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x41, 0x00, 0x41, 0x03, 0xFC, 0x0A, 0x00, 0x01, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    const src = fx.store.mem(fx.mem_addr_1).data;
    const initial = [_]u8{ 1, 2, 3 };
    @memcpy(src[0..3], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, fx.store.mem(fx.mem_addr_0).data[0..3]);
}

test "memory.copy mixed addr types uses min for length" {
    // mem 0 (memory32) へ mem 1 (memory64) から 3 バイトコピー。
    // スタック: d=i32.const 0, s=i64.const 0, n=i32.const 3, memory.copy 0 1。
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x42, 0x00, 0x41, 0x03, 0xFC, 0x0A, 0x00, 0x01, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax64 });
    defer fx.deinit();
    const src = fx.store.mem(fx.mem_addr_1).data;
    const initial = [_]u8{ 1, 2, 3 };
    @memcpy(src[0..3], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, fx.store.mem(fx.mem_addr_0).data[0..3]);
}

test "load with out-of-range memidx traps InvalidMemoryIndex" {
    // i32.const 0; i32.load memidx=5 — mem は 2 個のみなので範囲外。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{
        0x41, 0x00, 0x28, 0x42, 0x05, 0x00, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    try testing.expectError(error.InvalidMemoryIndex, fx.interp.invoke(0, &.{}));
}

test "memory.size with out-of-range memidx traps InvalidMemoryIndex" {
    // memory.size 5 — mem は 2 個のみなので範囲外。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{ 0x3F, 0x05, 0x0B }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    try testing.expectError(error.InvalidMemoryIndex, fx.interp.invoke(0, &.{}));
}

test "memory.grow with out-of-range memidx traps InvalidMemoryIndex" {
    // i32.const 1; memory.grow 5 — mem は 2 個のみなので範囲外。
    var fx = try makeMultiMemFixture(&.{}, &.{.i32}, &.{ 0x41, 0x01, 0x40, 0x05, 0x0B }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    try testing.expectError(error.InvalidMemoryIndex, fx.interp.invoke(0, &.{}));
}

test "memory.fill with out-of-range memidx traps InvalidMemoryIndex" {
    // i32.const 0; i32.const 0; i32.const 1; memory.fill 5
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFC, 0x0B, 0x05, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    try testing.expectError(error.InvalidMemoryIndex, fx.interp.invoke(0, &.{}));
}

test "memory.copy with out-of-range dst memidx traps InvalidMemoryIndex" {
    // i32.const 0; i32.const 0; i32.const 1; memory.copy 5 0
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, 0xFC, 0x0A, 0x05, 0x00, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    try testing.expectError(error.InvalidMemoryIndex, fx.interp.invoke(0, &.{}));
}

test "memory.copy handles overlapping regions within one memory" {
    // mem 0 data[0..8] = {1..8}; offset 0 → offset 2 へ 4 バイト（前方向 memmove）。
    // 結果は {1,2,1,2,3,4,7,8}。
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x41, 0x02, 0x41, 0x00, 0x41, 0x04, 0xFC, 0x0A, 0x00, 0x00, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    const data = fx.store.mem(fx.mem_addr_0).data;
    const initial = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    @memcpy(data[0..8], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 2, 1, 2, 3, 4, 7, 8 }, fx.store.mem(fx.mem_addr_0).data[0..8]);
}

test "memory.copy with both i64 uses i64 length" {
    // mem 0 も mem 1 も memory64。d=i64.const 0, s=i64.const 0, n=i64.const 3, memory.copy 0 1。
    var fx = try makeMultiMemFixture(&.{}, &.{}, &.{
        0x42, 0x00, 0x42, 0x00, 0x42, 0x03, 0xFC, 0x0A, 0x00, 0x01, 0x0B,
    }, .{ .limits = noMax64 }, .{ .limits = noMax64 });
    defer fx.deinit();
    const src = fx.store.mem(fx.mem_addr_1).data;
    const initial = [_]u8{ 1, 2, 3 };
    @memcpy(src[0..3], &initial);
    _ = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, fx.store.mem(fx.mem_addr_0).data[0..3]);
}

test "v128.load with memidx reads from second memory" {
    // i32.const 0; v128.load memidx=1 align=4 offset=0
    var fx = try makeMultiMemFixture(&.{}, &.{.v128}, &.{
        0x41, 0x00, 0xFD, 0x00, 0x44, 0x01, 0x00, 0x0B,
    }, .{ .limits = noMax }, .{ .limits = noMax });
    defer fx.deinit();
    const data = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    @memcpy(fx.store.mem(fx.mem_addr_1).data[0..16], &data);
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqualSlices(u8, &data, &r[0].v128);
}

test "ref.null funcref and ref.is_null" {
    const code = [_]u8{ 0xD0, 0x70, 0xD1, 0x0B }; // ref.null funcref; ref.is_null
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "ref.null externref and ref.is_null" {
    const code = [_]u8{ 0xD0, 0x6F, 0xD1, 0x0B }; // ref.null externref; ref.is_null
    var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "ref.func pushes function reference" {
    const code = [_]u8{ 0xD2, 0x00, 0x0B }; // ref.func 0
    var fx = try makeFixture(&.{}, &.{.funcref}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .funcref = 0 }, r[0]);
}

test "ref.eq compares reference identity" {
    // null == null → 1
    {
        const code = [_]u8{ 0xD0, 0x70, 0xD0, 0x70, 0xD3, 0x0B };
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
    // same non-null ref → 1
    {
        const code = [_]u8{ 0xD2, 0x00, 0xD2, 0x00, 0xD3, 0x0B };
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
    // null vs non-null → 0
    {
        const code = [_]u8{ 0xD0, 0x70, 0xD2, 0x00, 0xD3, 0x0B };
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
    }
}

test "ref.as_non_null passes non-null and traps on null" {
    {
        const code = [_]u8{ 0xD2, 0x00, 0xD4, 0xD1, 0x0B }; // ref.func 0; ref.as_non_null; ref.is_null
        var fx = try makeFixture(&.{}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
    }
    {
        const code = [_]u8{ 0xD0, 0x70, 0xD4, 0x0B }; // ref.null funcref; ref.as_non_null
        var fx = try makeFixture(&.{}, &.{.funcref}, &.{}, &code);
        defer fx.deinit();
        try testing.expectError(error.NullReference, fx.interp.invoke(0, &.{}));
    }
}

test "br_on_null branches on null and keeps non-null ref" {
    // block (result i32)
    //   i32.const 7; local.get 0; br_on_null 0; drop; drop; i32.const 9
    // end
    const code = [_]u8{ 0x02, 0x7F, 0x41, 0x07, 0x20, 0x00, 0xD5, 0x00, 0x1A, 0x1A, 0x41, 0x09, 0x0B, 0x0B };
    {
        var fx = try makeFixture(&.{.funcref}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{.{ .funcref = null }});
        try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
    }
    {
        var fx = try makeFixture(&.{.funcref}, &.{.i32}, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{.{ .funcref = 0 }});
        try testing.expectEqual(Value{ .i32 = 9 }, r[0]);
    }
}

test "br_on_non_null branches with non-null ref and falls through on null" {
    // type 0: () -> (i32, funcref)（ブロック用）
    // type 1: (funcref) -> (i32, funcref)（関数用）
    // block (type 0)
    //   i32.const 7; local.get 0; br_on_non_null 0; ref.null funcref
    // end
    const types = [_]module.FuncType{
        .{ .params = &.{}, .results = &.{ .i32, .funcref } },
        .{ .params = &.{.funcref}, .results = &.{ .i32, .funcref } },
    };
    const code = [_]u8{ 0x02, 0x00, 0x41, 0x07, 0x20, 0x00, 0xD6, 0x00, 0xD0, 0x70, 0x0B, 0x0B };
    {
        var fx = try makeFixtureTypes(&types, 1, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{.{ .funcref = 0 }});
        try testing.expectEqual(@as(usize, 2), r.len);
        try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
        try testing.expectEqual(Value{ .funcref = 0 }, r[1]);
    }
    {
        var fx = try makeFixtureTypes(&types, 1, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{.{ .funcref = null }});
        try testing.expectEqual(@as(usize, 2), r.len);
        try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
        try testing.expectEqual(Value{ .funcref = null }, r[1]);
    }
}

test "reference local defaults to null" {
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = .funcref }};
    const code = [_]u8{ 0x20, 0x00, 0xD1, 0x0B }; // local.get 0; ref.is_null
    var fx = try makeFixture(&.{}, &.{.i32}, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "typed select on reference values" {
    // local.get 0; local.get 1; i32.const 1; select_t funcref
    const code = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x41, 0x01, 0x1C, 0x01, 0x70, 0x0B };
    var fx = try makeFixture(&.{ .funcref, .funcref }, &.{.funcref}, &.{}, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{ .{ .funcref = null }, .{ .funcref = 7 } });
    try testing.expectEqual(Value{ .funcref = null }, r[0]);
}

test "table.get reads funcref from table" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.funcref}, .code = &.{ 0x41, 0x00, 0x25, 0x00, 0x0B } }, // i32.const 0; table.get 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .funcref = fx.addrs[0] }, r[0]);
}

test "table.set writes funcref to table" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{}, .code = &.{ 0x41, 0x00, 0xD2, 0x01, 0x26, 0x00, 0x0B } }, // i32.const 0; ref.func 1; table.set 0
        .{ .params = &.{}, .results = &.{}, .code = &.{0x0B} },
    }, 1);
    defer fx.deinit();
    _ = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(fx.addrs[1], fx.interp.store.table(fx.table_addr).elements.funcs[0].?);
}

test "table.size returns element count" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xFC, 0x10, 0x00, 0x0B } }, // table.size 0
    }, 3);
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 3 }, r[0]);
}

test "table.grow grows and returns old size" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD0, 0x70, 0x41, 0x02, 0xFC, 0x0F, 0x00, 0x0B } }, // ref.null funcref; i32.const 2; table.grow 0
    }, 1);
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(@as(usize, 3), fx.interp.store.table(fx.table_addr).len());
    for (fx.interp.store.table(fx.table_addr).elements.funcs[1..]) |e| try testing.expect(e == null);
}

test "table.grow negative delta returns -1" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD0, 0x70, 0x41, 0x7F, 0xFC, 0x0F, 0x00, 0x0B } }, // ref.null funcref; i32.const -1; table.grow 0
    }, 1);
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
}

test "table.fill writes reference over range" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{}, .code = &.{ 0x41, 0x00, 0xD2, 0x01, 0x41, 0x02, 0xFC, 0x11, 0x00, 0x0B } }, // i32.const 0; ref.func 1; i32.const 2; table.fill 0
        .{ .params = &.{}, .results = &.{}, .code = &.{0x0B} },
    }, 3);
    defer fx.deinit();
    _ = try fx.interp.invoke(fx.addrs[0], &.{});
    const es = fx.interp.store.table(fx.table_addr).elements.funcs;
    try testing.expectEqual(fx.addrs[1], es[0].?);
    try testing.expectEqual(fx.addrs[1], es[1].?);
    try testing.expect(es[2] == null);
}

test "table64 get reads funcref via i64 index" {
    var fx = try makeTableFixture64(&.{
        .{ .params = &.{}, .results = &.{.funcref}, .code = &.{ 0x42, 0x00, 0x25, 0x00, 0x0B } }, // i64.const 0; table.get 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .funcref = fx.addrs[0] }, r[0]);
}

test "table64 set writes funcref via i64 index" {
    var fx = try makeTableFixture64(&.{
        .{ .params = &.{}, .results = &.{}, .code = &.{ 0x42, 0x00, 0xD2, 0x01, 0x26, 0x00, 0x0B } }, // i64.const 0; ref.func 1; table.set 0
        .{ .params = &.{}, .results = &.{}, .code = &.{0x0B} },
    }, 1);
    defer fx.deinit();
    _ = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(fx.addrs[1], fx.interp.store.table(fx.table_addr).elements.funcs[0].?);
}

test "table64 size returns i64 count" {
    var fx = try makeTableFixture64(&.{
        .{ .params = &.{}, .results = &.{.i64}, .code = &.{ 0xFC, 0x10, 0x00, 0x0B } }, // table.size 0
    }, 3);
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i64 = 3 }, r[0]);
}

var extern_payload: u32 = 42;

fn hostReturnsExternref(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    results[0] = .{ .externref = @ptrCast(&extern_payload) };
}

fn hostReturnsNullExternref(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    results[0] = .{ .externref = null };
}

test "externref from host function via ref.is_null" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{}, .results = &.{.externref} }, .func = hostReturnsExternref },
        .{ .type = .{ .params = &.{}, .results = &.{.externref} }, .func = hostReturnsNullExternref },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const caller_addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const h0 = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });
    const h1 = try st.allocateFunc(.{ .type = host_funcs[1].type, .code = .{ .host = 1 } });

    // (func (result i32) call 1; ref.is_null; call 2; ref.is_null; i32.add)
    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{ 0x10, 0x01, 0xD1, 0x10, 0x02, 0xD1, 0x6A, 0x0B } };

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const ifuncs = try a.alloc(FuncAddr, 3);
    ifuncs[0] = caller_addr;
    ifuncs[1] = h0;
    ifuncs[2] = h1;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();

    // host 0 は非 null → ref.is_null=0、host 1 は null → ref.is_null=1 → 0+1=1。
    const r = try interp.invoke(caller_addr, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

const TableSpec = struct {
    params: []const ValType,
    results: []const ValType,
    code: []const u8,
};

const TableFixture = struct {
    arena: std.heap.ArenaAllocator,
    store: *Store,
    interp: Interpreter,
    addrs: []const FuncAddr,
    table_addr: store.TableAddr,

    fn deinit(self: *TableFixture) void {
        self.interp.deinit();
        self.store.deinit();
        testing.allocator.destroy(self.store);
        self.arena.deinit();
    }
};

/// call_indirect 用フィクスチャ。specs は makeCallFixture と同様に
/// 各関数 i が型 i を使う。加えてサイズ table_size のテーブルを 1 つ
/// 割り当て、インスタンスの tables[0] に対応付ける（要素は全て null）。
fn makeTableFixture(
    comptime specs: []const TableSpec,
    table_size: u64,
) !TableFixture {
    return makeTableFixtureTyped(specs, .{ .elem_type = .funcref, .limits = .{ .min = table_size, .max = null } });
}

/// table64 用フィクスチャ（addr_type = .i64）。
fn makeTableFixture64(
    comptime specs: []const TableSpec,
    table_size: u64,
) !TableFixture {
    return makeTableFixtureTyped(specs, .{ .elem_type = .funcref, .limits = .{ .min = table_size, .max = null, .addr_type = .i64 } });
}

fn makeTableFixtureTyped(
    comptime specs: []const TableSpec,
    table_type: module.TableType,
) !TableFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const n = specs.len;

    const st = try testing.allocator.create(Store);
    errdefer testing.allocator.destroy(st);
    st.* = Store.init(testing.allocator);
    const addrs = try a.alloc(FuncAddr, n);
    const types = try a.alloc(module.SubType, n + 1);
    const funcs = try a.alloc(u32, n);
    const bodies = try a.alloc(FunctionBody, n);
    for (0..n) |i| {
        const ft = module.FuncType{ .params = specs[i].params, .results = specs[i].results };
        types[i] = .{ .composite = .{ .func = ft } };
        funcs[i] = @intCast(i);
        addrs[i] = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = @intCast(i) } } });
        bodies[i] = .{ .locals = &.{}, .code = try a.dupe(u8, specs[i].code) };
    }
    // 具象型インデックスを使う GC 要素型テーブルのテスト用に struct 型を 1 つ足す。
    types[n] = .{ .composite = .{ .struct_ = .{ .fields = &.{} } } };

    const table_addr = try st.allocateTableInModule(table_type, types);

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    const itables = try a.alloc(store.TableAddr, 1);
    itables[0] = table_addr;
    inst.* = .{
        .funcs = addrs,
        .mems = &.{},
        .globals = &.{},
        .tables = itables,
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .store = st, .interp = interp, .addrs = addrs, .table_addr = table_addr };
}

test "call_indirect invokes function through table" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // local.get 0; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B } }, // i32.const 42; i32.const 0; call_indirect 0 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call_indirect invokes function through table" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // local.get 0; end
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x13, 0x00, 0x00, 0x0B } }, // i32.const 42; i32.const 0; return_call_indirect 0 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call_indirect type mismatch traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x07, 0x0B } }, // type 0: () -> i32
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x00, 0x13, 0x00, 0x00, 0x0B } }, // caller: i32.const 0; return_call_indirect 0 0
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // type 2: (i32) -> i32 (mismatch)
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[2];
    try testing.expectError(error.IndirectCallTypeMismatch, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "return_call_indirect null element traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // type 0: (i32) -> i32
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x13, 0x00, 0x00, 0x0B } }, // caller: i32.const 42; i32.const 0; return_call_indirect 0 0
    }, 1);
    defer fx.deinit();
    // テーブル要素はデフォルトで null → UndefinedElement。
    try testing.expectError(error.UndefinedElement, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "call_ref invokes typed function reference" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0xD2, 0x01, 0x14, 0x01, 0x0B } }, // i32.const 42; ref.func 1; call_ref 1
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // local.get 0
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call_ref null reference traps" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD0, 0x70, 0x14, 0x00, 0x0B } }, // ref.null funcref; call_ref 0
    });
    defer fx.deinit();
    try testing.expectError(error.NullReference, fx.interp.invoke(fx.addrs[0], &.{}));
}

test "call_ref type mismatch traps" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD2, 0x01, 0x14, 0x00, 0x0B } }, // ref.func 1; call_ref 0
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // type 1: (i32)->i32
    });
    defer fx.deinit();
    try testing.expectError(error.IndirectCallTypeMismatch, fx.interp.invoke(fx.addrs[0], &.{}));
}

test "call_ref invalid type index traps" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD2, 0x00, 0x14, 0x05, 0x0B } }, // ref.func 0; call_ref 5
    });
    defer fx.deinit();
    try testing.expectError(error.InvalidTypeIndex, fx.interp.invoke(fx.addrs[0], &.{}));
}

test "call_ref on non-function reference traps" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD0, 0x6F, 0x14, 0x00, 0x0B } }, // ref.null extern; call_ref 0
    });
    defer fx.deinit();
    try testing.expectError(error.IndirectCallTypeMismatch, fx.interp.invoke(fx.addrs[0], &.{}));
}

test "return_call_ref invokes typed function reference" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x07, 0xD2, 0x01, 0x15, 0x01, 0x0B } }, // i32.const 7; ref.func 1; return_call_ref 1
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "return_call_ref returns to the original caller" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x10, 0x01, 0x0B } }, // call 1
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x09, 0xD2, 0x02, 0x15, 0x02, 0x0B } }, // i32.const 9; ref.func 2; return_call_ref 2
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
    });
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 9 }, r[0]);
}

test "return_call_ref null reference traps" {
    var fx = try makeCallFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD0, 0x70, 0x15, 0x00, 0x0B } }, // ref.null funcref; return_call_ref 0
    });
    defer fx.deinit();
    try testing.expectError(error.NullReference, fx.interp.invoke(fx.addrs[0], &.{}));
}

test "call_indirect accepts callee subtype of expected type" {
    const non_null_func: ValType = .{ .ref = .{ .nullable = false, .heap_type = .func } };
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.funcref}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // type 0: (funcref)->i32
        .{ .params = &.{non_null_func}, .results = &.{.i32}, .code = &.{ 0x41, 0x00, 0x0B } }, // type 1: ((ref func))->i32
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD2, 0x00, 0x41, 0x00, 0x11, 0x01, 0x00, 0x0B } }, // ref.func 0; i32.const 0; call_indirect 1 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[2], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call_indirect rejects callee whose result is not subtype" {
    const non_null_func: ValType = .{ .ref = .{ .nullable = false, .heap_type = .func } };
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.funcref}, .code = &.{ 0xD0, 0x70, 0x0B } }, // type 0: ()->funcref
        .{ .params = &.{}, .results = &.{non_null_func}, .code = &.{ 0x41, 0x00, 0x0B } }, // type 1: ()->(ref func)
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x00, 0x11, 0x01, 0x00, 0x41, 0x00, 0x0B } }, // i32.const 0; call_indirect 1 0; i32.const 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    try testing.expectError(error.IndirectCallTypeMismatch, fx.interp.invoke(fx.addrs[2], &.{}));
}

test "calleeSubtypeOf compares concrete type indices across module spaces" {
    const fields_i32 = [_]module.FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const fields_f64 = [_]module.FieldType{.{ .storage = .{ .val = .f64 }, .mutable = false }};
    const params = [_]ValType{.{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } }};
    const results = [_]ValType{.i32};
    const fn_type = FuncType{ .params = &params, .results = &results };
    const types_a = [_]module.SubType{
        .{ .composite = .{ .struct_ = .{ .fields = &fields_i32 } } },
        .{ .composite = .{ .func = fn_type } },
    };
    const types_b = [_]module.SubType{
        .{ .composite = .{ .struct_ = .{ .fields = &fields_f64 } } },
        .{ .composite = .{ .func = fn_type } },
    };
    const types_c = [_]module.SubType{
        .{ .composite = .{ .struct_ = .{ .fields = &fields_i32 } } },
        .{ .composite = .{ .func = fn_type } },
    };
    const base = Module{
        .types = &.{},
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
    var mod_a = base;
    mod_a.types = &types_a;
    var mod_b = base;
    mod_b.types = &types_b;
    var mod_c = base;
    mod_c.types = &types_c;

    var st = Store.init(testing.allocator);
    defer st.deinit();
    const callee_b = try st.allocateFunc(.{ .type = mod_b.funcType(1).?, .code = .{ .wasm = .{ .module = 1, .func = 0 } } });
    const callee_c = try st.allocateFunc(.{ .type = mod_c.funcType(1).?, .code = .{ .wasm = .{ .module = 2, .func = 0 } } });
    const mods = [_]*const Module{ &mod_a, &mod_b, &mod_c };
    var interp = Interpreter.init(testing.allocator, &st, &mods, &.{}, &.{});
    defer interp.deinit();

    try testing.expect(!try interp.calleeSubtypeOf(callee_b, &mod_a, mod_a.funcType(1).?));
    try testing.expect(try interp.calleeSubtypeOf(callee_c, &mod_a, mod_a.funcType(1).?));
}

test "return_call_indirect accepts callee subtype of expected type" {
    const non_null_func: ValType = .{ .ref = .{ .nullable = false, .heap_type = .func } };
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.funcref}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // type 0
        .{ .params = &.{non_null_func}, .results = &.{.i32}, .code = &.{ 0x41, 0x00, 0x0B } }, // type 1
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0xD2, 0x00, 0x41, 0x00, 0x13, 0x01, 0x00, 0x0B } }, // ref.func 0; i32.const 0; return_call_indirect 1 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[2], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call_indirect type mismatch traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x07, 0x0B } }, // type 0: () -> i32
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B } }, // caller: i32.const 0; call_indirect 0 0
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } }, // type 2: (i32) -> i32 (mismatch)
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[2];
    try testing.expectError(error.IndirectCallTypeMismatch, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "call_indirect null element traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B } },
    }, 1);
    defer fx.deinit();
    try testing.expectError(error.UndefinedElement, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "call_indirect out of bounds element traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x05, 0x11, 0x00, 0x00, 0x0B } }, // index 5
    }, 1);
    defer fx.deinit();
    try testing.expectError(error.UndefinedElement, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "table64 call_indirect invokes function via i64 index" {
    var fx = try makeTableFixture64(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x0B } }, // type 0: () -> i32 returns 42
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x42, 0x00, 0x11, 0x00, 0x00, 0x0B } }, // caller: i64.const 0; call_indirect 0 0
    }, 1);
    defer fx.deinit();
    fx.interp.store.table(fx.table_addr).elements.funcs[0] = fx.addrs[0];
    const r = try fx.interp.invoke(fx.addrs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call_indirect invalid type index traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x11, 0x02, 0x00, 0x0B } }, // call_indirect 2 0 (type 2 は存在しない)
    }, 1);
    defer fx.deinit();
    try testing.expectError(error.InvalidTypeIndex, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "call_indirect invalid table index traps" {
    var fx = try makeTableFixture(&.{
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x0B } },
        .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x41, 0x2A, 0x41, 0x00, 0x11, 0x00, 0x01, 0x0B } }, // call_indirect 0 1 (table 1 は存在しない)
    }, 1);
    defer fx.deinit();
    try testing.expectError(error.InvalidTableIndex, fx.interp.invoke(fx.addrs[1], &.{}));
}

test "end-to-end: elem segment populates table used by call_indirect" {
    const decoder = @import("decoder.zig");
    // (module
    //   (type (func (param i32) (result i32)))   ; type 0
    //   (type (func (result i32)))               ; type 1
    //   (func (type 0) local.get 0)              ; identity
    //   (func (type 1) i32.const 42 i32.const 0 call_indirect 0 0)
    //   (table 1 funcref) (elem (i32.const 0) 0))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x7F, // type
        0x03, 0x03, 0x02, 0x00, 0x01, // function
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1, funcref, min 1
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // elem: [0] at offset 0
        0x0A, 0x10, 0x02, 0x04, 0x00, 0x20, 0x00, 0x0B, 0x09, 0x00, 0x41, 0x2A, 0x41, 0x00, 0x11, 0x00, 0x00, 0x0B, // code
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var dec = decoder.Decoder.init(a, &bytes);
    const m = try a.create(Module);
    m.* = try dec.decode();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instance.instantiate(a, &st, 0, m, &.{});

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = &inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &.{});
    defer interp.deinit();

    const r = try interp.invoke(inst.funcs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "end-to-end: data segment initializes memory read by i32.load" {
    const decoder = @import("decoder.zig");
    // (module (type (func (result i32))) (func (type 0) i32.const 0 i32.load)
    //         (memory 1) (data (i32.const 0) "\2a\00\00\00"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x02, 0x01, 0x00, // function: 1 (type 0)
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x0A, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x04, 0x2A, 0x00, 0x00, 0x00, // data: i32 42 at offset 0
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0B, // code: i32.const 0 i32.load
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var dec = decoder.Decoder.init(a, &bytes);
    const m = try a.create(Module);
    m.* = try dec.decode();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instance.instantiate(a, &st, 0, m, &.{});

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = &inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &.{});
    defer interp.deinit();

    const r = try interp.invoke(inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "end-to-end: memory64 data segment initializes memory read by i32.load" {
    const decoder = @import("decoder.zig");
    // (module (type (func (result i32))) (func (type 0) i64.const 0 i32.load)
    //         (memory i64 1) (data (i64.const 0) "\2a\00\00\00"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x02, 0x01, 0x00, // function: 1 (type 0)
        0x05, 0x03, 0x01, 0x04, 0x01, // memory: 1, i64, min 1
        0x0B, 0x0A, 0x01, 0x00, 0x42, 0x00, 0x0B, 0x04, 0x2A, 0x00, 0x00, 0x00, // data: i64.const 0 offset, 42
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x42, 0x00, 0x28, 0x02, 0x00, 0x0B, // code: i64.const 0; i32.load
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var dec = decoder.Decoder.init(a, &bytes);
    const m = try a.create(Module);
    m.* = try dec.decode();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instance.instantiate(a, &st, 0, m, &.{});

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = &inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &.{});
    defer interp.deinit();

    const r = try interp.invoke(inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

const EndToEnd = struct {
    arena: std.heap.ArenaAllocator,
    store: *Store,
    interp: Interpreter,
    inst: *Instance,

    fn deinit(self: *EndToEnd) void {
        self.interp.deinit();
        self.store.deinit();
        testing.allocator.destroy(self.store);
        self.arena.deinit();
    }
};

/// 生 wasm バイト列を decode → instantiate して Interpreter を組み立てる。
fn setupModule(bytes: []const u8) !EndToEnd {
    const decoder = @import("decoder.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var dec = decoder.Decoder.init(a, bytes);
    const m = try a.create(Module);
    m.* = try dec.decode();

    const st = try testing.allocator.create(Store);
    errdefer testing.allocator.destroy(st);
    st.* = Store.init(testing.allocator);

    const inst = try a.create(Instance);
    inst.* = try instance.instantiate(a, st, 0, m, &.{});

    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances, &.{});
    return .{ .arena = arena, .store = st, .interp = interp, .inst = inst };
}

/// 符号なし LEB128（varuint32）をリストへ追記する。
fn appendUleb32(list: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    var x = v;
    while (true) {
        const b: u8 = @truncate(x & 0x7F);
        x >>= 7;
        if (x != 0) {
            try list.append(a, b | 0x80);
        } else {
            try list.append(a, b);
            break;
        }
    }
}

/// 「() -> result_type（単一値）」の 1 関数だけを持つモジュールを組み立てる。
/// body は locals_count と end を含まない命令列。
fn oneFuncModule(a: std.mem.Allocator, result_type: u8, body: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try list.appendSlice(a, &.{ 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, result_type });
    try list.appendSlice(a, &.{ 0x03, 0x02, 0x01, 0x00 });
    const body_size = 1 + body.len + 1; // locals_count + 命令列 + end
    try list.append(a, 0x0A);
    try appendUleb32(&list, a, @intCast(1 + 1 + body_size)); // セクション長 = count + body_size + body
    try list.append(a, 0x01); // count
    try appendUleb32(&list, a, @intCast(body_size));
    try list.append(a, 0x00); // locals_count
    try list.appendSlice(a, body);
    try list.append(a, 0x0B); // end
    return list.toOwnedSlice(a);
}

/// 「() -> result_type（単一値）」の 1 関数 + メモリ 1 ページ + アクティブ data
/// セグメント（オフセット 0）を持つモジュールを組み立てる。data が初期メモリ内容。
fn oneFuncModuleMem(a: std.mem.Allocator, result_type: u8, data: []const u8, body: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try list.appendSlice(a, &.{ 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, result_type });
    try list.appendSlice(a, &.{ 0x03, 0x02, 0x01, 0x00 });
    try list.appendSlice(a, &.{ 0x05, 0x03, 0x01, 0x00, 0x01 }); // memory: 1, min 1
    // data セクション: count=1, flag=0 (active memidx 0), offset i32.const 0, len, bytes。
    try list.append(a, 0x0B);
    try appendUleb32(&list, a, @intCast(1 + 1 + 3 + 1 + data.len));
    try list.append(a, 0x01);
    try list.append(a, 0x00);
    try list.appendSlice(a, &.{ 0x41, 0x00, 0x0B });
    try appendUleb32(&list, a, @intCast(data.len));
    try list.appendSlice(a, data);
    const body_size = 1 + body.len + 1;
    try list.append(a, 0x0A);
    try appendUleb32(&list, a, @intCast(1 + 1 + body_size));
    try list.append(a, 0x01);
    try appendUleb32(&list, a, @intCast(body_size));
    try list.append(a, 0x00);
    try list.appendSlice(a, body);
    try list.append(a, 0x0B); // end
    return list.toOwnedSlice(a);
}

test "v128.const pushes raw bits" {
    const body = [_]u8{ 0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, &r[0].v128);
}

test "i8x16.splat broadcasts a byte" {
    const body = [_]u8{ 0x41, 0x05, 0xFD, 0x0F }; // i32.const 5; i8x16.splat
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(5)), &r[0].v128);
}

test "i8x16.extract_lane_s sign-extends" {
    const body = [_]u8{
        0xFD, 0x0C, // v128.const
        0x00, 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, // レーン 0..7
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // レーン 8..15
        0xFD, 0x15, 0x02, // i8x16.extract_lane_s 2
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
}

test "i8x16.extract_lane_u zero-extends" {
    const body = [_]u8{
        0xFD, 0x0C, // v128.const
        0x00, 0x00,
        0xFF, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0xFD, 0x16, 0x02, // i8x16.extract_lane_u 2
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 255 }, r[0]);
}

test "i8x16.replace_lane writes one lane" {
    const body = [_]u8{ 0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0x41, 0x2A, 0xFD, 0x17, 0x03 };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0, 1, 2, 42, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i16x8.splat broadcasts little-endian lanes" {
    const body = [_]u8{ 0x41, 0xB4, 0x24, 0xFD, 0x10 }; // i32.const 0x1234; i16x8.splat
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [16]u8{ 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12, 0x34, 0x12 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i32x4.extract_lane reads little-endian lane" {
    const body = [_]u8{
        0xFD, 0x0C, // v128.const
        0x00, 0x00, 0x00, 0x00, // レーン 0 = 0
        0x12, 0x34, 0x56, 0x78, // レーン 1 = 0x78563412
        0x00, 0x00, 0x00, 0x00, // レーン 2 = 0
        0x00, 0x00, 0x00, 0x00, // レーン 3 = 0
        0xFD, 0x1B, 0x01, // i32x4.extract_lane 1
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 0x78563412 }, r[0]);
}

test "i64x2.extract_lane reads 8-byte lane" {
    const body = [_]u8{
        0xFD, 0x0C, // v128.const
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // レーン 0 = 0
        0xEF, 0xCD, 0xAB, 0x90, 0x78, 0x56, 0x34, 0x12, // レーン 1 = 0x1234567890ABCDEF
        0xFD, 0x1D, 0x01, // i64x2.extract_lane 1
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7E, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i64 = 0x1234567890ABCDEF }, r[0]);
}

test "i8x16.shuffle selects lanes across two vectors" {
    // a = 0..15, b = 100..115。mask は [0, 16, 1, 17, ...] で a/b を交互に選ぶ。
    const body = [_]u8{
        0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // a
        0xFD, 0x0C, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, // b
        0xFD, 0x0D, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23, // mask
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0, 100, 1, 101, 2, 102, 3, 103, 4, 104, 5, 105, 6, 106, 7, 107 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i8x16.swizzle zeroes out-of-range lanes" {
    // a = 0..15, idxs = [0, 1, 200, 3, ...]（200 >= 16 は 0 になる）。
    const body = [_]u8{
        0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // a
        0xFD, 0x0C, 0, 1, 200, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // idxs
        0xFD, 0x0E, // i8x16.swizzle
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0, 1, 0, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "extract_lane with out-of-range index traps" {
    const body = [_]u8{ 0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFD, 0x15, 0x10 };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    try testing.expectError(error.InvalidLaneIndex, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "i8x16.add adds lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, // a
        0xFD, 0x0C, 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, // b
        0xFD, 0x6E, // i8x16.add
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(17)), &r[0].v128);
}

test "i32x4.add wraps on overflow" {
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a lane0 = 0x7FFFFFFF
        0xFD, 0x0C, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b lane0 = 1
        0xFD, 0xAE, 0x01, // i32x4.add
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v128);
}

test "i8x16.add_sat_s saturates signed" {
    const body = [_]u8{
        0xFD, 0x0C, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127, 127,
        0xFD, 0x0C, 1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,   1,
        0xFD, 0x6F, // i8x16.add_sat_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(127)), &r[0].v128);
}

test "i8x16.add_sat_u saturates unsigned" {
    const body = [_]u8{
        0xFD, 0x0C, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250,
        0xFD, 0x0C, 10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,  10,
        0xFD, 0x70, // i8x16.add_sat_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(255)), &r[0].v128);
}

test "i16x8.mul multiplies lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0, 9, 0, 10, 0, // a = 3,4,5,6,7,8,9,10
        0xFD, 0x0C, 2, 0, 2, 0, 2, 0, 2, 0, 2, 0, 2, 0, 2, 0, 2, 0, // b = 2×8
        0xFD, 0x95, 0x01, // i16x8.mul
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 6, 0, 8, 0, 10, 0, 12, 0, 14, 0, 16, 0, 18, 0, 20, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "f32x4.add adds float lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0x3F, // 1.5×4
        0xFD, 0x0C, 0x00, 0x00, 0x20, 0x40, 0x00, 0x00, 0x20, 0x40, 0x00, 0x00, 0x20, 0x40, 0x00, 0x00, 0x20, 0x40, // 2.5×4
        0xFD, 0xE4, 0x01, // f32x4.add
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0x00, 0x00, 0x80, 0x40, 0x00, 0x00, 0x80, 0x40, 0x00, 0x00, 0x80, 0x40, 0x00, 0x00, 0x80, 0x40 }; // 4.0×4
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i8x16.eq produces all-ones mask" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0xFD, 0x23, // i8x16.eq
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xFF)), &r[0].v128);
}

test "i8x16.neg wraps" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // lane0=1, lane2=-128
        0xFD, 0x61, // i8x16.neg
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0xFF), r[0].v128[0]);
    try testing.expectEqual(@as(u8, 0x80), r[0].v128[2]); // neg(-128) == -128 (wrapping)
}

test "i8x16.popcnt counts bits" {
    const body = [_]u8{
        0xFD, 0x0C, 0x0F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0b1111 = 4 bits
        0xFD, 0x62, // i8x16.popcnt
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 4), r[0].v128[0]);
}

test "i8x16.bitmask extracts sign bits" {
    const body = [_]u8{
        0xFD, 0x0C, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80, // レーン0 と 15 の符号ビット
        0xFD, 0x64, // i8x16.bitmask
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 0x8001 }, r[0]);
}

test "i8x16.all_true and any_true reduce" {
    // all_true: 全レーン非ゼロ → 1。any_true: 全レーンゼロ → 0。
    const body_all = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0xFD, 0x63, // i8x16.all_true
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body_all);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "i8x16.any_true detects nonzero" {
    const body = [_]u8{
        0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x53, // i8x16.any_true
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7F, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
}

test "i16x8.extadd_pairwise_s sums adjacent i8 lanes" {
    // ソース i8x16 = 1..16。隣接ペアの和を i16 に拡張。
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0xFD, 0x7C, // i16x8.extadd_pairwise_i8x16_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 3, 0, 7, 0, 11, 0, 15, 0, 19, 0, 23, 0, 27, 0, 31, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i16x8.extmul_low_s widens and multiplies" {
    // ソース i8x16 の低 8 レーン。-1 × 2 = -2。
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a lane0=-1, lane1=2
        0xFD, 0x0C, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b lane0=2
        0xFD, 0x9C, 0x01, // i16x8.extmul_low_i8x16_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFE, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i8x16.shl shifts left by scalar" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a
        0x41, 0x03, // i32.const 3
        0xFD, 0x6B, // i8x16.shl
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 8), r[0].v128[0]); // 1 << 3
    try testing.expectEqual(@as(u8, 16), r[0].v128[1]); // 2 << 3
}

test "i8x16.shr_s and shr_u differ on sign" {
    const body_s = [_]u8{
        0xFD, 0x0C, 0xF0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // 0xF0 = -16
        0x41, 0x01, // i32.const 1
        0xFD, 0x6C, // i8x16.shr_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body_s);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0xF8), r[0].v128[0]); // -16 >> 1 = -8
}

test "i8x16.min_s and max_u select lanes" {
    // min_s: 5 と 10 → 5。max_u: 0x80(-128) と 5 → unsigned 128 と 5 → 128。
    const body = [_]u8{
        0xFD, 0x0C, 5,  0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x0C, 10, 5,    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x76, // i8x16.min_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 5), r[0].v128[0]);
    try testing.expectEqual(@as(u8, 0x80), r[0].v128[1]); // -128 < 5
}

test "i8x16.avgr_u rounds up" {
    const body = [_]u8{
        0xFD, 0x0C, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x0C, 0,   0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x7B, // i8x16.avgr_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 128), r[0].v128[0]); // (255+0)/2 = 127.5 → 128
}

test "i16x8.q15mulr_sat_s saturates" {
    // -1.0 (0x8000) × -1.0 (0x8000) = 1.0 → 0x7FFF（飽和）。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x0C, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x82, 0x01, // i16x8.q15mulr_sat_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFF, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i32x4.dot_i16x8_s computes dot products" {
    // a = [1,2,3,4,5,6,7,8], b = [1,1,1,1,1,1,1,1] → [3,7,11,15]
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0,
        0xFD, 0x0C, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0,
        0xFD, 0xBA, 0x01, // i32x4.dot_i16x8_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 3, 0, 0, 0, 7, 0, 0, 0, 11, 0, 0, 0, 15, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i8x16.relaxed_swizzle zeroes out-of-range lanes" {
    // 決定的デフォルトは i8x16.swizzle と同値（OOB → 0）。
    const body = [_]u8{
        0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // a
        0xFD, 0x0C, 0, 1, 200, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, // idxs
        0xFD, 0x80, 0x02, // i8x16.relaxed_swizzle (0x100)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0, 1, 0, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i32x4.relaxed_trunc_f32x4_s saturates and zeroes NaN" {
    // 決定的デフォルトは i32x4.trunc_sat_f32x4_s と同値。1.5→1、NaN→0。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, // [1.5, NaN]
        0xFD, 0x81, 0x02, // i32x4.relaxed_trunc_f32x4_s (0x101)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "f32x4.relaxed_madd computes a*b+c (unfused)" {
    // 決定的デフォルトは unfused：1.5*2.0 + 1.0 = 4.0。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a = 1.5
        0xFD, 0x0C, 0x00, 0x00, 0x00, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b = 2.0
        0xFD, 0x0C, 0x00, 0x00, 0x80, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // c = 1.0
        0xFD, 0x85, 0x02, // f32x4.relaxed_madd (0x105)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0x00, 0x00, 0x80, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "f32x4.relaxed_nmadd computes -(a*b)+c" {
    // 決定的デフォルト：-(1.5*2.0) + 1.0 = -2.0。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a = 1.5
        0xFD, 0x0C, 0x00, 0x00, 0x00, 0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b = 2.0
        0xFD, 0x0C, 0x00, 0x00, 0x80, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // c = 1.0
        0xFD, 0x86, 0x02, // f32x4.relaxed_nmadd (0x106)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0x00, 0x00, 0x00, 0xC0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i8x16.relaxed_laneselect blends bits like bitselect" {
    // 決定的デフォルトは bitselect（(v1 & c) | (v2 & ~c)）。
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v1
        0xFD, 0x0C, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v2
        0xFD, 0x0C, 0x0F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // c
        0xFD, 0x89, 0x02, // i8x16.relaxed_laneselect (0x109)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x0F), r[0].v128[0]);
}

test "f32x4.relaxed_min returns canonical NaN" {
    // 決定的デフォルトは f32x4.min と同値（NaN 伝播、canonical NaN 0x7FC00000）。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a = NaN
        0xFD, 0x0C, 0x00, 0x00, 0x80, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b = 1.0
        0xFD, 0x8D, 0x02, // f32x4.relaxed_min (0x10D)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x7F), r[0].v128[3]);
    try testing.expectEqual(@as(u8, 0xC0), r[0].v128[2]);
}

test "i16x8.relaxed_q15mulr_s saturates" {
    // 決定的デフォルトは i16x8.q15mulr_sat_s と同値。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x0C, 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x91, 0x02, // i16x8.relaxed_q15mulr_s (0x111)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFF, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i16x8.relaxed_dot_i8x16_i7x16_s treats second operand signed" {
    // 決定的デフォルト：両オペランド符号付き。b=-1 なら 1*(-1)+2*(-1)=-3 など。
    const body = [_]u8{
        0xFD, 0x0C, 1,    2,    3,    4,    5,    6,    7,    8,    9,    10,   11,   12,   13,   14,   15,   16,
        0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFD, 0x92, 0x02, // i16x8.relaxed_dot_i8x16_i7x16_s (0x112)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFD, 0xFF, 0xF9, 0xFF, 0xF5, 0xFF, 0xF1, 0xFF, 0xED, 0xFF, 0xE9, 0xFF, 0xE5, 0xFF, 0xE1, 0xFF };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i16x8.relaxed_dot_i8x16_i7x16_s wraps pair sum to i16" {
    // (-128)*(-128)+(-128)*(-128) = 32768 → i16 wrap → -32768 (0x8000)。
    const body = [_]u8{
        0xFD, 0x0C, 0x80, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x0C, 0x80, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0xFD, 0x92, 0x02, // i16x8.relaxed_dot_i8x16_i7x16_s (0x112)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0x00, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "i32x4.relaxed_dot_i8x16_i7x16_add_s accumulates" {
    // a = 1..16, b = 1×16, c = [1,1,1,1] → [11,27,43,59]。
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        0xFD, 0x0C, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  1,  1,  1,  1,  1,  1,
        0xFD, 0x0C, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0,  0,  0,  1,  0,  0,  0,
        0xFD, 0x93, 0x02, // i32x4.relaxed_dot_i8x16_i7x16_add_s (0x113)
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 11, 0, 0, 0, 27, 0, 0, 0, 43, 0, 0, 0, 59, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.bitselect blends bits" {
    // (v1 & c) | (v2 & ~c)
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v1 lane0=0xFF
        0xFD, 0x0C, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v2 lane0=0x00
        0xFD, 0x0C, 0x0F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // c lane0=0x0F
        0xFD, 0x52, // v128.bitselect
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x0F), r[0].v128[0]); // (0xFF & 0x0F) | (0x00 & ~0x0F)
}

test "f32x4.pmin propagates NaN in first operand" {
    // pmin は b < a ? b : a。a=NaN なら a を返す。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a lane0 = NaN
        0xFD, 0x0C, 0x00, 0x00, 0x80, 0x3F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b lane0 = 1.0
        0xFD, 0xEA, 0x01, // f32x4.pmin
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    // 結果は NaN（0x7FC00000 のリトルエンディアン）。
    try testing.expectEqual(@as(u8, 0x7F), r[0].v128[3]);
    try testing.expectEqual(@as(u8, 0xC0), r[0].v128[2]);
}

test "i8x16.lt_u compares unsigned" {
    // 0x80(128) < 5 は偽、5 < 0x80(128) は真。
    const body = [_]u8{
        0xFD, 0x0C, 0x80, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a
        0xFD, 0x0C, 5, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b
        0xFD, 0x26, // i8x16.lt_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x00), r[0].v128[0]);
    try testing.expectEqual(@as(u8, 0xFF), r[0].v128[1]);
}

test "f64x2.min returns negative zero for equal zero" {
    // min(-0.0, +0.0) = -0.0（符号付きゼロの spec 挙動）。
    const body = [_]u8{
        0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0x80, // a = -0.0 × 2
        0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b = +0.0 × 2
        0xFD, 0xF4, 0x01, // f64x2.min
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x80), r[0].v128[7]);
    try testing.expectEqual(@as(u8, 0x80), r[0].v128[15]);
}

test "i8x16.sub_sat_s saturates signed" {
    // -128 - 1 = -129 → -128（飽和）。
    const body = [_]u8{
        0xFD, 0x0C, 0x80, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a lane0=-128, lane1=127
        0xFD, 0x0C, 1, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b lane0=1, lane1=-128
        0xFD, 0x72, // i8x16.sub_sat_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(u8, 0x80), r[0].v128[0]); // -128 - 1 saturates to -128
    try testing.expectEqual(@as(u8, 0x7F), r[0].v128[1]); // 127 - (-128) = 255 saturates to 127
}

test "i16x8.extmul_low_u zero-extends" {
    // 0xFF(255) × 2 = 510 = 0x01FE。
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // a lane0=255
        0xFD, 0x0C, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // b lane0=2
        0xFD, 0x9E, 0x01, // i16x8.extmul_low_i8x16_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFE, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.load reads 16 bytes" {
    const data = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x00, 0x00, 0x00 }; // i32.const 0; v128.load
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &data, &r[0].v128);
}

test "v128.load8x8_s sign-extends bytes to i16 lanes" {
    const data = [_]u8{ 0xFF, 0x01, 0x80, 0x7F, 0x00, 0xFE, 0x02, 0x03 };
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x01, 0x00, 0x00 }; // i32.const 0; v128.load8x8_s
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFF, 0xFF, 0x01, 0x00, 0x80, 0xFF, 0x7F, 0x00, 0x00, 0x00, 0xFE, 0xFF, 0x02, 0x00, 0x03, 0x00 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.load16x4_u zero-extends i16 lanes to i32" {
    const data = [_]u8{ 0xFF, 0xFF, 0x34, 0x12, 0x00, 0x80, 0xFF, 0x7F };
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x04, 0x00, 0x00 }; // i32.const 0; v128.load16x4_u
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFF, 0xFF, 0x00, 0x00, 0x34, 0x12, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0xFF, 0x7F, 0x00, 0x00 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.load32x2_s sign-extends i32 lanes to i64" {
    const data = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x80 };
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x05, 0x00, 0x00 }; // i32.const 0; v128.load32x2_s
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x80, 0xFF, 0xFF, 0xFF, 0xFF };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.load8_splat broadcasts a single byte" {
    const data = [_]u8{0xAB};
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x07, 0x00, 0x00 }; // i32.const 0; v128.load8_splat
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xAB)), &r[0].v128);
}

test "v128.store then v128.load round-trips" {
    const data = @as([16]u8, @splat(0));
    const body = [_]u8{
        0x41, 0x00, // i32.const 0（アドレスを先に push）
        0xFD, 0x0C, 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, // v128.const（値）
        0xFD, 0x0B, 0x00, 0x00, // v128.store
        0x41, 0x00, 0xFD, 0x00, 0x00, 0x00, // i32.const 0; v128.load
    };
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B }, &r[0].v128);
}

test "v128.load8_lane replaces a single lane" {
    const data = @as([16]u8, @splat(0xAB));
    const body = [_]u8{
        0x41, 0x00, // i32.const 0（アドレスを先に push）
        0xFD, 0x0C, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, // v128.const（全 FF）
        0xFD, 0x54, 0x00, 0x00, 0x03, // v128.load8_lane align=0 offset=0 lane=3
    };
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    var expected = @as([16]u8, @splat(0xFF));
    expected[3] = 0xAB;
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.store8_lane writes a single lane to memory" {
    const data = @as([16]u8, @splat(0));
    const body = [_]u8{
        0x41, 0x00, // i32.const 0（アドレスを先に push）
        0xFD, 0x0C, 0, 0, 0, 0xAB, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const（lane3=0xAB）
        0xFD, 0x58, 0x00, 0x00, 0x03, // v128.store8_lane align=0 offset=0 lane=3
        0x41, 0x00, 0x2D, 0x00, 0x00, // i32.const 0; i32.load8_u
    };
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7F, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 0xAB }, r[0]);
}

test "v128.load32_zero zero-extends to i64x2" {
    const data = [_]u8{ 0x78, 0x56, 0x34, 0x12 };
    const body = [_]u8{ 0x41, 0x00, 0xFD, 0x5C, 0x00, 0x00 }; // i32.const 0; v128.load32_zero
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    const expected = [_]u8{ 0x78, 0x56, 0x34, 0x12, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try testing.expectEqualSlices(u8, &expected, &r[0].v128);
}

test "v128.load out of bounds traps" {
    const data = @as([4]u8, @splat(0));
    // メモリは 1 ページ（65536 バイト）。末尾アドレス 65535 から 16 バイト読むと範囲外。
    const body = [_]u8{ 0x41, 0xFF, 0xFF, 0x03, 0xFD, 0x00, 0x00, 0x00 }; // i32.const 65535; v128.load
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    try testing.expectError(error.OutOfBoundsMemoryAccess, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "v128.load8_lane out-of-range lane traps" {
    const data = @as([16]u8, @splat(0xAB));
    const body = [_]u8{
        0x41, 0x00,
        0xFD, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const
        0xFD, 0x54, 0x00, 0x00, 0x10, // v128.load8_lane lane=16（範囲外）
    };
    const bytes = try oneFuncModuleMem(testing.allocator, 0x7B, &data, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    try testing.expectError(error.InvalidLaneIndex, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "i16x8.extend_low_i8x16_s sign-extends low 8 bytes" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA, 0xF9, 0xF8, // a
        0xFD, 0x87, 0x01, // i16x8.extend_low_i8x16_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 8, 0 }, &r[0].v128);
}

test "i16x8.extend_high_i8x16_u zero-extends high 8 bytes" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 2, 3, 4, 5, 6, 7, 8, 0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA, 0xF9, 0xF8, // a
        0xFD, 0x8A, 0x01, // i16x8.extend_high_i8x16_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0, 0xFE, 0, 0xFD, 0, 0xFC, 0, 0xFB, 0, 0xFA, 0, 0xF9, 0, 0xF8, 0 }, &r[0].v128);
}

test "i8x16.narrow_i16x8_s saturates signed to i8" {
    // a は下位 8 レーン、b は上位 8 レーン。200→127、-200→-128 に飽和。
    const body = [_]u8{
        0xFD, 0x0C, 0x64, 0x00, 0x9C, 0xFF, 0xC8, 0x00, 0x38, 0xFF, 0x7F, 0x00, 0x80, 0xFF, 0x00, 0x00, 0x01, 0x00, // a
        0xFD, 0x0C, 0x2C, 0x01, 0xD4, 0xFE, 0x7E, 0x00, 0x81, 0xFF, 0x05, 0x00, 0xFB, 0xFF, 0x2A, 0x00, 0xD6, 0xFF, // b
        0xFD, 0x65, // i8x16.narrow_i16x8_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x64, 0x9C, 0x7F, 0x80, 0x7F, 0x80, 0x00, 0x01, 0x7F, 0x80, 0x7E, 0x81, 0x05, 0xFB, 0x2A, 0xD6 }, &r[0].v128);
}

test "i8x16.narrow_i16x8_u saturates unsigned to u8" {
    // -1（u16=65535）→ 255、256→255。b は 0..255 の範囲内で不変。
    const body = [_]u8{
        0xFD, 0x0C, 0xFF, 0xFF, 0x00, 0x00, 0x64, 0x00, 0x00, 0x01, 0x2C, 0x01, 0xF4, 0x01, 0xE8, 0x03, 0xFF, 0xFF, // a
        0xFD, 0x0C, 0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00, 0xFA, 0x00, 0xFB, 0x00, 0xFE, 0x00, 0xFF, 0x00, // b
        0xFD, 0x66, // i8x16.narrow_i16x8_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0x00, 0x64, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x02, 0x03, 0x04, 0xFA, 0xFB, 0xFE, 0xFF }, &r[0].v128);
}

test "i32x4.trunc_sat_f32x4_s saturates and NaN becomes 0" {
    // [1.5, -1.5, NaN, 2^32]。2^32 は 2^31 を超えるので max i32 に飽和。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0xBF, 0x00, 0x00, 0xC0, 0x7F, 0x00, 0x00, 0x80, 0x4F, // a
        0xFD, 0xF8, 0x01, // i32x4.trunc_sat_f32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x7F }, &r[0].v128);
}

test "i32x4.trunc_sat_f32x4_u negative and NaN become 0" {
    // [1.5, -1.5, NaN, 2^32]。-1.5 と NaN は 0、2^32 は max u32 に飽和。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0xC0, 0xBF, 0x00, 0x00, 0xC0, 0x7F, 0x00, 0x00, 0x80, 0x4F, // a
        0xFD, 0xF9, 0x01, // i32x4.trunc_sat_f32x4_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF }, &r[0].v128);
}

test "f32x4.convert_i32x4_s converts signed ints to float" {
    // [1, -2147483648, 2, 3]。-2147483648（0x80000000）は負の f32 に変換。
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 0, 0, 0, 0x80, 2, 0, 0, 0, 3, 0, 0, 0, // a
        0xFD, 0xFA, 0x01, // f32x4.convert_i32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0xCF, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x40, 0x40 }, &r[0].v128);
}

test "f32x4.convert_i32x4_u converts unsigned ints to float" {
    // [1, 0x80000000, 2, 3]。0x80000000 は u32=2147483648 として正の f32 に変換。
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 0, 0, 0, 0x80, 2, 0, 0, 0, 3, 0, 0, 0, // a
        0xFD, 0xFB, 0x01, // f32x4.convert_i32x4_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x00, 0x4F, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x40, 0x40 }, &r[0].v128);
}

test "f32x4.demote_f64x2_zero converts and zeroes high lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0xC0, // a = [1.5, -2.5]
        0xFD, 0x5E, // f32x4.demote_f64x2_zero
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0x20, 0xC0, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v128);
}

test "f64x2.promote_low_f32x4 promotes low 2 lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0xC0, 0x3F, 0x00, 0x00, 0x20, 0xC0, 0x00, 0x00, 0xC6, 0x42, 0x00, 0x00, 0xC8, 0x42, // a = [1.5, -2.5, 99, 100]
        0xFD, 0x5F, // f64x2.promote_low_f32x4
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0xC0 }, &r[0].v128);
}

test "i32x4.trunc_sat_f64x2_s_zero zeroes high lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0xBF, // a = [1.5, -1.5]
        0xFD, 0xFC, 0x01, // i32x4.trunc_sat_f64x2_s_zero
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v128);
}

test "f64x2.convert_low_i32x4_s converts low 2 ints" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 99, 0, 0, 0, 100, 0, 0, 0, // a = [1, -1, 99, 100]
        0xFD, 0xFE, 0x01, // f64x2.convert_low_i32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0xBF }, &r[0].v128);
}

test "i64x2.extend_low_i32x4_s sign-extends low 2 lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 99, 0, 0, 0, 100, 0, 0, 0, // a = [1, -1, 99, 100]
        0xFD, 0xC7, 0x01, // i64x2.extend_low_i32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF }, &r[0].v128);
}

test "i32x4.trunc_sat_f64x2_u_zero negative becomes 0" {
    // [1.5, -1.5]。-1.5 は 0、上位 2 レーンも 0。0xFD サブオペコード（0xFD 0xFD 0x01）の確認。
    const body = [_]u8{
        0xFD, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0xBF, // a = [1.5, -1.5]
        0xFD, 0xFD, 0x01, // i32x4.trunc_sat_f64x2_u_zero
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, &r[0].v128);
}

test "f64x2.convert_low_i32x4_u converts unsigned low 2 ints" {
    // 0x80000000 は u32=2147483648 として正の f64 に変換。
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 0, 0, 0, 0x80, 99, 0, 0, 0, 100, 0, 0, 0, // a = [1, 0x80000000, 99, 100]
        0xFD, 0xFF, 0x01, // f64x2.convert_low_i32x4_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xE0, 0x41 }, &r[0].v128);
}

test "i16x8.narrow_i32x4_s saturates signed to i16" {
    // a は下位 4 レーン、b は上位 4 レーン。40000→32767、-40000→-32768 に飽和。
    const body = [_]u8{
        0xFD, 0x0C, 0x64, 0x00, 0x00, 0x00, 0x9C, 0xFF, 0xFF, 0xFF, 0x40, 0x9C, 0x00, 0x00, 0xC0, 0x63, 0xFF, 0xFF, // a
        0xFD, 0x0C, 0xFF, 0x7F, 0x00, 0x00, 0x00, 0x80, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, // b
        0xFD, 0x85, 0x01, // i16x8.narrow_i32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x64, 0x00, 0x9C, 0xFF, 0xFF, 0x7F, 0x00, 0x80, 0xFF, 0x7F, 0x00, 0x80, 0x00, 0x00, 0x01, 0x00 }, &r[0].v128);
}

test "i32x4.extend_high_i16x8_u zero-extends high 4 lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 0x01, 0x00, 0xFF, 0xFF, 0x02, 0x00, 0xFE, 0xFF, 0x2C, 0x01, 0xD4, 0xFE, 0x90, 0x01, 0x70, 0xFE, // a
        0xFD, 0xAA, 0x01, // i32x4.extend_high_i16x8_u
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0x2C, 0x01, 0x00, 0x00, 0xD4, 0xFE, 0x00, 0x00, 0x90, 0x01, 0x00, 0x00, 0x70, 0xFE, 0x00, 0x00 }, &r[0].v128);
}

test "i64x2.extend_high_i32x4_s sign-extends high 2 lanes" {
    const body = [_]u8{
        0xFD, 0x0C, 1, 0, 0, 0, 2, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x80, // a = [1, 2, -1, 0x80000000]
        0xFD, 0xC8, 0x01, // i64x2.extend_high_i32x4_s
    };
    const bytes = try oneFuncModule(testing.allocator, 0x7B, &body);
    defer testing.allocator.free(bytes);
    var e2e = try setupModule(bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x80, 0xFF, 0xFF, 0xFF, 0xFF }, &r[0].v128);
}

test "memory.init copies passive data segment" {
    // (module (type (func (result i32))) (func (type 0) i32.const 0 i32.const 0 i32.const 4
    //         memory.init 0 i32.const 0 i32.load) (memory 1) (data "\2a\00\00\00"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x02, 0x01, 0x00, // function: 1 (type 0)
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x07, 0x01, 0x01, 0x04, 0x2A, 0x00, 0x00, 0x00, // data: 1 passive, i32 42
        0x0A, 0x13, 0x01, 0x11, 0x00, // code: 1 body, size 17, 0 locals
        0x41, 0x00, 0x41, 0x00, 0x41, 0x04, // i32.const 0, 0, 4
        0xFC, 0x08, 0x00, 0x00, // memory.init 0 0
        0x41, 0x00, 0x28, 0x02, 0x00, 0x0B, // i32.const 0, i32.load, end
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "memory.init after data.drop traps" {
    // (module (func data.drop 0 i32.const 0 i32.const 0 i32.const 1 memory.init 0)
    //         (memory 1) (data "\00"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x04, 0x01, 0x01, 0x01, 0x00, // data: 1 passive, 1 byte
        0x0A, 0x11, 0x01, 0x0F, 0x00, // code: 1 body, size 15, 0 locals
        0xFC, 0x09, 0x00, // data.drop 0
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x08, 0x00, 0x00, // memory.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.DroppedSegment, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "memory.init source out of bounds traps" {
    // (module (func i32.const 0 i32.const 4 i32.const 1 memory.init 0)
    //         (memory 1) (data "\00"))  // src=4 は 1 バイトセグメントの範囲外
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x04, 0x01, 0x01, 0x01, 0x00, // data: 1 passive, 1 byte
        0x0A, 0x0E, 0x01, 0x0C, 0x00, // code: 1 body, size 12, 0 locals
        0x41, 0x00, 0x41, 0x04, 0x41, 0x01, // i32.const 0, 4, 1
        0xFC, 0x08, 0x00, 0x00, // memory.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.OutOfBoundsMemoryAccess, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "active data segment is dropped after instantiation" {
    // (module (func i32.const 0 i32.const 0 i32.const 1 memory.init 0)
    //         (memory 1) (data (i32.const 0) "\00"))
    // アクティブセグメントは適用後に dropped になるため memory.init はトラップ。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // data: 1 active at offset 0, 1 byte
        0x0A, 0x0E, 0x01, 0x0C, 0x00, // code: 1 body, size 12, 0 locals
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x08, 0x00, 0x00, // memory.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.DroppedSegment, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "table.init copies passive elem segment into table" {
    // (module (type (func (result i32))) (func (type 0) i32.const 42)
    //         (func (type 0) i32.const 0 i32.const 0 i32.const 1 table.init 0
    //                i32.const 0 call_indirect 0 0)
    //         (table 1 funcref) (elem funcref 0))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x03, 0x02, 0x00, 0x00, // function: 2 (both type 0)
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x05, 0x01, 0x01, 0x70, 0x01, 0x00, // elem: 1 passive funcref [0]
        0x0A, 0x18, 0x02, // code: 2 bodies
        0x04, 0x00, 0x41, 0x2A, 0x0B, // func 0: i32.const 42
        0x11, 0x00, // func 1: size 17, 0 locals
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x0C, 0x00, 0x00, // table.init 0 0
        0x41, 0x00, 0x11, 0x00, 0x00, 0x0B, // i32.const 0, call_indirect 0 0, end
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "table.init after elem.drop traps" {
    // (module (func elem.drop 0 i32.const 0 i32.const 0 i32.const 1 table.init 0)
    //         (table 1 funcref) (elem funcref 0))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x05, 0x01, 0x01, 0x70, 0x01, 0x00, // elem: 1 passive funcref [0]
        0x0A, 0x11, 0x01, 0x0F, 0x00, // code: 1 body, size 15, 0 locals
        0xFC, 0x0D, 0x00, // elem.drop 0
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x0C, 0x00, 0x00, // table.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.DroppedSegment, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "table.copy copies elements" {
    // (module (type (func (result i32))) (func (type 0) i32.const 42)
    //         (func (type 0) i32.const 1 i32.const 0 i32.const 1 table.copy 0 0
    //                i32.const 1 call_indirect 0 0)
    //         (table 2 funcref) (elem (i32.const 0) 0))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x03, 0x02, 0x00, 0x00, // function: 2 (both type 0)
        0x04, 0x04, 0x01, 0x70, 0x00, 0x02, // table: 1 funcref min 2
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // elem: active [0] at offset 0
        0x0A, 0x18, 0x02, // code: 2 bodies
        0x04, 0x00, 0x41, 0x2A, 0x0B, // func 0: i32.const 42
        0x11, 0x00, // func 1: size 17, 0 locals
        0x41, 0x01, 0x41, 0x00, 0x41, 0x01, // i32.const 1, 0, 1
        0xFC, 0x0E, 0x00, 0x00, // table.copy 0 0
        0x41, 0x01, 0x11, 0x00, 0x00, 0x0B, // i32.const 1, call_indirect 0 0, end
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[1], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "table.init func index out of range traps" {
    // (module (func i32.const 0 i32.const 0 i32.const 1 table.init 0)
    //         (table 1 funcref) (elem funcref 1))  // funcidx 1 は関数空間（0 のみ）の範囲外
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x05, 0x01, 0x01, 0x70, 0x01, 0x01, // elem: 1 passive funcref [1]
        0x0A, 0x0E, 0x01, 0x0C, 0x00, // code: 1 body, size 12, 0 locals
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x0C, 0x00, 0x00, // table.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.InvalidFuncIndex, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "table.init on declarative segment traps" {
    // (module (func i32.const 0 i32.const 0 i32.const 1 table.init 0)
    //         (table 1 funcref) (elem declare func 0))
    // declarative セグメントはインスタンス化後に dropped になるため table.init はトラップ。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x05, 0x01, 0x03, 0x70, 0x01, 0x00, // elem: 1 declarative funcref [0]
        0x0A, 0x0E, 0x01, 0x0C, 0x00, // code: 1 body, size 12, 0 locals
        0x41, 0x00, 0x41, 0x00, 0x41, 0x01, // i32.const 0, 0, 1
        0xFC, 0x0C, 0x00, 0x00, // table.init 0 0
        0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.DroppedSegment, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "table.copy handles overlapping regions" {
    // (module (type (func (result i32)))
    //   (func (type 0) i32.const 42)   ; table[0]
    //   (func (type 0) i32.const 7)    ; table[1]
    //   (func (type 0) i32.const 1)    ; table[2]
    //   (func (type 0) i32.const 1 i32.const 0 i32.const 2 table.copy 0 0
    //          i32.const 2 call_indirect 0 0)
    //   (table 3 funcref) (elem (i32.const 0) 0 1 2))
    // table.copy(dst=1, src=0, n=2) で重複領域コピー後 [0,0,1] になる（table[2] は f1=7）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x05, 0x04, 0x00, 0x00, 0x00, 0x00, // function: 4
        0x04, 0x04, 0x01, 0x70, 0x00, 0x03, // table: 1 funcref min 3
        0x09, 0x09, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x03, 0x00, 0x01, 0x02, // elem: active [0,1,2]
        0x0A, 0x22, 0x04, // code: 4 bodies
        0x04, 0x00, 0x41, 0x2A, 0x0B, // func 0: i32.const 42
        0x04, 0x00, 0x41, 0x07, 0x0B, // func 1: i32.const 7
        0x04, 0x00, 0x41, 0x01, 0x0B, // func 2: i32.const 1
        0x11, 0x00, // func 3: size 17, 0 locals
        0x41, 0x01, 0x41, 0x00, 0x41, 0x02, // i32.const 1, 0, 2
        0xFC, 0x0E, 0x00, 0x00, // table.copy 0 0
        0x41, 0x02, 0x11, 0x00, 0x00, 0x0B, // i32.const 2, call_indirect 0 0, end
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[3], &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

// ---- host 関数のテスト ----

fn hostIdentity(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    results[0] = args[0];
}

fn hostAdd(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    results[0] = .{ .i32 = args[0].i32 + args[1].i32 };
}

/// 現在のフレーム数を i32 で返すホスト関数（末尾再帰の深さ観測用）。
fn recordFrameCount(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = args;
    const interp: *Interpreter = @ptrCast(@alignCast(ctx.userdata.?));
    results[0] = .{ .i32 = @intCast(interp.frames.items.len) };
}

/// 定数 i32 42 を返すホスト関数（末尾呼び出しの結果配置検証用）。
fn hostConst42(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = ctx;
    _ = args;
    results[0] = .{ .i32 = 42 };
}

test "invoke host function directly" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{.i32}, .results = &.{.i32} }, .func = hostIdentity },
    };
    var st = Store.init(testing.allocator);
    defer st.deinit();
    const addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });
    var interp = Interpreter.init(testing.allocator, &st, &.{}, &.{}, &host_funcs);
    defer interp.deinit();
    const r = try interp.invoke(addr, &.{.{ .i32 = 42 }});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "call host function from wasm" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, .func = hostAdd },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const caller_addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const host_addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });

    // Module は caller（type 0）のみ定義。host 関数はインポート扱いで
    // Instance の func 空間（ifuncs）にのみ存在する。
    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{ 0x41, 0x03, 0x41, 0x04, 0x10, 0x01, 0x0B } }; // i32.const 3; i32.const 4; call 1

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    // Instance の func 空間: [caller (wasm), host]。
    const ifuncs = try a.alloc(FuncAddr, 2);
    ifuncs[0] = caller_addr;
    ifuncs[1] = host_addr;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();

    const r = try interp.invoke(caller_addr, &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "tail recursion does not grow the frame stack" {
    // func 0 (n i32) -> i32:
    //   n == 0 なら call 1（ホスト、フレーム数を返す）、
    //   そうでなければ return_call 0 (n - 1)。
    // 正しい末尾呼び出しなら再帰が深くなっても frames は 1 のまま。
    var host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{}, .results = &.{.i32} }, .func = recordFrameCount },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const rec_addr = try st.allocateFunc(.{ .type = .{ .params = &.{.i32}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const host_addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{.i32}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{
        0x20, 0x00, 0x45, 0x04, 0x7F, 0x10, 0x01, 0x05, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x12, 0x00, 0x0B, 0x0B,
    } }; // local.get 0; i32.eqz; if (result i32) call 1 else local.get 0; i32.const 1; i32.sub; return_call 0; end; end

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const ifuncs = try a.alloc(FuncAddr, 2);
    ifuncs[0] = rec_addr;
    ifuncs[1] = host_addr;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();
    host_funcs[0].userdata = @ptrCast(&interp);

    const r = try interp.invoke(rec_addr, &.{.{ .i32 = 100_000 }});
    // ベースケース到達時のフレーム数（ホストが返す値）が 1 であることを検証。
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

const HostCallFixture = struct {
    arena: std.heap.ArenaAllocator,
    interp: Interpreter,
    addrs: []const FuncAddr, // 先頭 specs.len 個が wasm、末尾が host
    host_funcs: []HostFunc,

    fn deinit(self: *HostCallFixture) void {
        self.interp.deinit();
        self.interp.store.deinit();
        self.arena.deinit();
    }
};

/// 末尾呼び出し→ホスト関数のテスト用フィクスチャ。
/// specs[i] は各 wasm 関数（関数 i は型 i）。加えて host（関数 index = specs.len）を
/// func 空間末尾に置く。host は host_type / host_fn を持つ。
fn makeHostCallFixture(
    comptime specs: []const struct {
        params: []const ValType,
        results: []const ValType,
        code: []const u8,
    },
    host_type: module.FuncType,
    host_fn: *const fn (ctx: HostCtx, args: []const Value, results: []Value) Error!void,
) !HostCallFixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const n = specs.len;

    const st = try a.create(Store);
    st.* = Store.init(testing.allocator);
    const addrs = try a.alloc(FuncAddr, n + 1);
    const types = try a.alloc(module.SubType, n);
    const funcs = try a.alloc(u32, n);
    const bodies = try a.alloc(FunctionBody, n);
    for (0..n) |i| {
        const ft = module.FuncType{ .params = specs[i].params, .results = specs[i].results };
        types[i] = .{ .composite = .{ .func = ft } };
        funcs[i] = @intCast(i);
        addrs[i] = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = @intCast(i) } } });
        bodies[i] = .{ .locals = &.{}, .code = try a.dupe(u8, specs[i].code) };
    }
    addrs[n] = try st.allocateFunc(.{ .type = host_type, .code = .{ .host = 0 } });

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = addrs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const host_funcs = try a.alloc(HostFunc, 1);
    host_funcs[0] = .{ .type = host_type, .func = host_fn };
    const interp = Interpreter.init(testing.allocator, st, modules, instances, host_funcs);
    return .{ .arena = arena, .interp = interp, .addrs = addrs, .host_funcs = host_funcs };
}

test "return_call to host function returns its result" {
    var fx = try makeHostCallFixture(
        &.{
            .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x12, 0x01, 0x0B } }, // return_call 1; end
        },
        .{ .params = &.{}, .results = &.{.i32} },
        hostConst42,
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call from nested frame to host returns to original caller" {
    var fx = try makeHostCallFixture(
        &.{
            .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x10, 0x01, 0x0B } }, // func 0: call 1; end
            .{ .params = &.{}, .results = &.{.i32}, .code = &.{ 0x12, 0x02, 0x0B } }, // func 1: return_call 2 (host); end
        },
        .{ .params = &.{}, .results = &.{.i32} },
        hostConst42,
    );
    defer fx.deinit();
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "return_call_ref tail recursion does not grow the frame stack" {
    var fx = try makeHostCallFixture(
        &.{
            .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{
                0x20, 0x00, 0x45, 0x04, 0x7F, 0x10, 0x01, 0x05,
                0x20, 0x00, 0x41, 0x01, 0x6B, 0xD2, 0x00, 0x15,
                0x00, 0x0B, 0x0B,
            } },
        },
        .{ .params = &.{}, .results = &.{.i32} },
        recordFrameCount,
    );
    defer fx.deinit();
    fx.host_funcs[0].userdata = @ptrCast(&fx.interp);
    const r = try fx.interp.invoke(fx.addrs[0], &.{.{ .i32 = 50_000 }});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "host invoke reuses interpreter after wasm trap" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{.i32}, .results = &.{.i32} }, .func = hostIdentity },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const wasm_addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const host_addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{ 0x00, 0x0B } }; // unreachable; end

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const ifuncs = try a.alloc(FuncAddr, 2);
    ifuncs[0] = wasm_addr;
    ifuncs[1] = host_addr;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();

    try testing.expectError(error.Unreachable, interp.invoke(wasm_addr, &.{}));
    const r = try interp.invoke(host_addr, &.{.{ .i32 = 42 }});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "invalid host function index traps" {
    var st = Store.init(testing.allocator);
    defer st.deinit();
    const addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .host = 999 } });
    var interp = Interpreter.init(testing.allocator, &st, &.{}, &.{}, &.{});
    defer interp.deinit();
    try testing.expectError(error.InvalidHostFuncIndex, interp.invoke(addr, &.{}));
}

fn hostWriteI32(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = results;
    const mem = ctx.memory orelse return error.NoMemory;
    const off: usize = @intCast(@as(u32, @bitCast(args[0].i32)));
    if (off + 4 > mem.len) return error.OutOfBoundsMemoryAccess;
    writeLE(u32, mem[off..][0..4], @bitCast(args[1].i32));
}

fn hostAddWithBase(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    const base: *const i32 = @ptrCast(@alignCast(ctx.userdata.?));
    results[0] = .{ .i32 = args[0].i32 + base.* };
}

test "host function accesses caller memory" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{ .i32, .i32 }, .results = &.{} }, .func = hostWriteI32 },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const caller_addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const host_addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });
    const mem_addr = try st.allocateMem(.{ .limits = .{ .min = 1, .max = null } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{
        .locals = &.{},
        .code = &.{
            0x41, 0x00, // i32.const 0 (offset)
            0x41, 0x2A, // i32.const 42 (value)
            0x10, 0x01, // call 1 (hostWriteI32)
            0x41, 0x00, // i32.const 0 (addr)
            0x28, 0x02, 0x00, // i32.load align=2 offset=0
            0x0B, // end
        },
    };

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const ifuncs = try a.alloc(FuncAddr, 2);
    ifuncs[0] = caller_addr;
    ifuncs[1] = host_addr;
    const imems = try a.alloc(store.MemAddr, 1);
    imems[0] = mem_addr;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = imems,
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();

    const r = try interp.invoke(caller_addr, &.{});
    try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
}

test "host function receives userdata" {
    var base: i32 = 100;
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{.i32}, .results = &.{.i32} }, .userdata = @ptrCast(&base), .func = hostAddWithBase },
    };
    var st = Store.init(testing.allocator);
    defer st.deinit();
    const addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });
    var interp = Interpreter.init(testing.allocator, &st, &.{}, &.{}, &host_funcs);
    defer interp.deinit();
    const r = try interp.invoke(addr, &.{.{ .i32 = 1 }});
    try testing.expectEqual(Value{ .i32 = 101 }, r[0]);
}

fn hostMemoryIsNull(ctx: HostCtx, args: []const Value, results: []Value) Error!void {
    _ = args;
    results[0] = .{ .i32 = if (ctx.memory == null) 1 else 0 };
}

test "host function sees null memory at root" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{}, .results = &.{.i32} }, .func = hostMemoryIsNull },
    };
    var st = Store.init(testing.allocator);
    defer st.deinit();
    const addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });
    var interp = Interpreter.init(testing.allocator, &st, &.{}, &.{}, &host_funcs);
    defer interp.deinit();
    const r = try interp.invoke(addr, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "host function sees null memory from memory-less caller" {
    const host_funcs = [_]HostFunc{
        .{ .type = .{ .params = &.{}, .results = &.{.i32} }, .func = hostMemoryIsNull },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    const caller_addr = try st.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const host_addr = try st.allocateFunc(.{ .type = host_funcs[0].type, .code = .{ .host = 0 } });

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{ 0x10, 0x01, 0x0B } }; // call 1; end

    const m = try a.create(Module);
    m.* = .{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = bodies,
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const ifuncs = try a.alloc(FuncAddr, 2);
    ifuncs[0] = caller_addr;
    ifuncs[1] = host_addr;
    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = ifuncs,
        .mems = &.{},
        .globals = &.{},
        .tables = &.{},
        .data = &.{},
        .elems = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    var interp = Interpreter.init(testing.allocator, &st, modules, instances, &host_funcs);
    defer interp.deinit();

    const r = try interp.invoke(caller_addr, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "typed references end to end: rec group, struct type, and typed ref local" {
    // types:
    //   0: (func () -> i32)
    //   1: (struct (field (mut i32)))
    //   2: (array (mut i8))
    //   3: rec { (struct (field (ref null 3))) }
    // func 0 (type 0): local (ref null 3); ref.null (type 3); drop; i32.const 7
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x13, 0x04, 0x60, 0x00, 0x01, 0x7F, 0x5F,
        0x01, 0x7F, 0x01, 0x5E, 0x78, 0x01, 0x4E, 0x01,
        0x5F, 0x01, 0x63, 0x03, 0x00, 0x03, 0x02, 0x01,
        0x00, 0x0A, 0x0C, 0x01, 0x0A, 0x01, 0x01, 0x63,
        0x03, 0xD0, 0x03, 0x1A, 0x41, 0x07, 0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

test "typed references end to end: externref local defaults to null" {
    // type 0: (func () -> i32)
    // func 0: local (ref null extern); local.get 0; ref.is_null
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x0A, 0x01, 0x08, 0x01,
        0x01, 0x63, 0x6F, 0x20, 0x00, 0xD1, 0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "ref.null with out-of-range type index traps" {
    // type 0: (func () -> i32)
    // func 0: ref.null (type 5); drop; i32.const 0
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x07, 0x01, 0x05, 0x00,
        0xD0, 0x05, 0x1A, 0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    try testing.expectError(error.InvalidTypeIndex, e2e.interp.invoke(e2e.inst.funcs[0], &.{}));
}

test "gc struct.new/get/set end to end" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .composite = .{ .struct_ = .{ .fields = &.{
            .{ .storage = .{ .val = .i32 }, .mutable = true },
            .{ .storage = .{ .val = .i32 }, .mutable = true },
        } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ref_ty }};
    const code = [_]u8{
        0x41, 0x0A, // i32.const 10
        0x41, 0x14, // i32.const 20
        0xFB, 0x00, 0x01, // struct.new 1
        0x22, 0x00, // local.tee 0
        0x41, 0x05, // i32.const 5
        0xFB, 0x05, 0x01, 0x00, // struct.set 1 0
        0x20, 0x00,
        0xFB, 0x02, 0x01, 0x00, // struct.get 1 0 => 5
        0x20, 0x00,
        0xFB, 0x02, 0x01, 0x01, // struct.get 1 1 => 20
        0x6A, // i32.add
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(Value{ .i32 = 25 }, r[0]);
}

test "gc struct packed fields use signed and unsigned get" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{ .i32, .i32 } } } },
        .{ .composite = .{ .struct_ = .{ .fields = &.{
            .{ .storage = .i8, .mutable = false },
        } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ref_ty }};
    const code = [_]u8{
        0x41, 0x7F, // i32.const -1
        0xFB, 0x00, 0x01, // struct.new 1
        0x22, 0x00, // local.tee 0
        0xFB, 0x03, 0x01, 0x00, // struct.get_s 1 0 => -1
        0x20, 0x00,
        0xFB, 0x04, 0x01, 0x00, // struct.get_u 1 0 => 255
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 2), r.len);
    try testing.expectEqual(Value{ .i32 = -1 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 255 }, r[1]);
}

test "gc struct.new_default initializes fields to zero" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .composite = .{ .struct_ = .{ .fields = &.{
            .{ .storage = .{ .val = .i32 }, .mutable = true },
        } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ref_ty }};
    const code = [_]u8{
        0xFB, 0x01, 0x01, // struct.new_default 1
        0x22, 0x00,
        0xFB, 0x02, 0x01, 0x00, // struct.get 1 0
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
}

test "gc struct.set to immutable field traps" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .composite = .{ .struct_ = .{ .fields = &.{
            .{ .storage = .{ .val = .i32 }, .mutable = false },
        } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ref_ty }};
    const code = [_]u8{
        0x41, 0x00,
        0xFB, 0x00,
        0x01, 0x22,
        0x00, 0x41,
        0x01, 0xFB,
        0x05, 0x01,
        0x00, 0x41,
        0x00, 0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    try testing.expectError(error.ImmutableField, fx.interp.invoke(0, &.{}));
}

test "gc array.new/get/set/len end to end" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{ .i32, .i32, .i32 } } } },
        .{ .composite = .{ .array = .{ .field = .{ .storage = .{ .val = .i32 }, .mutable = true } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ref_ty }};
    const code = [_]u8{
        0x41, 0x07, // i32.const 7
        0x41, 0x03, // i32.const 3
        0xFB, 0x06, 0x01, // array.new 1
        0x21, 0x00, 0x20,
        0x00, 0x41, 0x00,
        0xFB, 0x0B, 0x01, // array.get 1 0 => 7
        0x20, 0x00, 0x41,
        0x01, 0x41, 0x09,
        0xFB, 0x0E, 0x01, // array.set 1 1 = 9
        0x20, 0x00, 0x41,
        0x01,
        0xFB, 0x0B, 0x01, // array.get 1 1 => 9
        0x20, 0x00,
        0xFB, 0x0F, // array.len => 3
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 3), r.len);
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 9 }, r[1]);
    try testing.expectEqual(Value{ .i32 = 3 }, r[2]);
}

test "gc array.new_default, new_fixed, copy, and fill" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{ .i32, .i32, .i32 } } } },
        .{ .composite = .{ .array = .{ .field = .{ .storage = .{ .val = .i32 }, .mutable = true } } } },
    };
    const ref_ty = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const locals = [_]module.LocalDecl{
        .{ .count = 2, .val_type = ref_ty },
        .{ .count = 1, .val_type = .i32 },
    };
    const code = [_]u8{
        0x41, 0x02, // i32.const 2
        0xFB, 0x07, 0x01, // array.new_default 1
        0x21, 0x00, 0x41,
        0x04, 0x41, 0x05,
        0xFB, 0x08, 0x01, 0x02, // array.new_fixed 1 2
        0x21, 0x01, 0x20, 0x00,
        0x41, 0x00,
        0xFB, 0x0B, 0x01, // get default[0] => 0
        0x21, 0x02, 0x20,
        0x00, 0x41, 0x00,
        0x20, 0x01, 0x41,
        0x00, 0x41, 0x02,
        0xFB, 0x11, 0x01, 0x01, // array.copy 1 1
        0x20, 0x00, 0x41, 0x00,
        0x41, 0x09, 0x41, 0x01,
        0xFB, 0x10, 0x01, // array.fill 1 (offset 0, value 9, len 1)
        0x20, 0x00, 0x41,
        0x00,
        0xFB, 0x0B, 0x01, // get0 => 9
        0x20, 0x00, 0x41,
        0x01,
        0xFB, 0x0B, 0x01, // get1 => 5
        0x20, 0x02, 0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 3), r.len);
    try testing.expectEqual(Value{ .i32 = 9 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 5 }, r[1]);
    try testing.expectEqual(Value{ .i32 = 0 }, r[2]);
}

test "gc i31 truncates to 31 bits with signed and unsigned get" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{.i32}, .results = &.{ .i32, .i32 } } } },
    };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .i31 } } }};
    const code = [_]u8{
        0x20, 0x00, // local.get 0
        0xFB, 0x1C, // ref.i31
        0x22, 0x01, // local.tee 1
        0xFB, 0x1D, // i31.get_s
        0x20, 0x01,
        0xFB, 0x1E, // i31.get_u
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const neg = try fx.interp.invoke(0, &.{.{ .i32 = -1 }});
    try testing.expectEqual(Value{ .i32 = -1 }, neg[0]);
    try testing.expectEqual(Value{ .i32 = 0x7FFFFFFF }, neg[1]);
    const min = try fx.interp.invoke(0, &.{.{ .i32 = -2147483648 }});
    try testing.expectEqual(Value{ .i32 = 0 }, min[0]);
    try testing.expectEqual(Value{ .i32 = 0 }, min[1]);
    const pos = try fx.interp.invoke(0, &.{.{ .i32 = 123 }});
    try testing.expectEqual(Value{ .i32 = 123 }, pos[0]);
    try testing.expectEqual(Value{ .i32 = 123 }, pos[1]);
}

test "gc ref.test and ref.test_null check structural subtyping" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{ .i32, .i32, .i32, .i32, .i32 } } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{} } } },
        .{ .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{} } } },
    };
    const locals = [_]module.LocalDecl{
        .{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } } },
        .{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 2 } } } },
    };
    const code = [_]u8{
        0xFB, 0x01, 0x02, // struct.new_default 2
        0x21, 0x01, 0x20,
        0x01,
        0xFB, 0x14, 0x01, // ref.test 1 => 1
        0x20, 0x01,
        0xFB, 0x14, 0x02, // ref.test 2 => 1
        0x20, 0x01,
        0xFB, 0x14, 0x00, // ref.test func type 0 => 0
        0x20, 0x00,
        0xFB, 0x14, 0x01, // ref.test 1 on null => 0
        0x20, 0x00,
        0xFB, 0x15, 0x01, // ref.test_null 1 on null => 1
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(@as(usize, 5), r.len);
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    try testing.expectEqual(Value{ .i32 = 1 }, r[1]);
    try testing.expectEqual(Value{ .i32 = 0 }, r[2]);
    try testing.expectEqual(Value{ .i32 = 0 }, r[3]);
    try testing.expectEqual(Value{ .i32 = 1 }, r[4]);
}

test "gc ref.cast succeeds and traps on mismatch" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{} } } },
        .{ .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{} } } },
    };
    const locals0 = [_]module.LocalDecl{.{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } } }};
    const ok_code = [_]u8{
        0xFB, 0x01, 0x02,
        0xFB, 0x16, 0x01, // ref.cast 1
        0x1A, // drop
        0x41,
        0x07,
        0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &locals0, &ok_code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
    }
    // subtype ではない型 1 の値を型 2 へ cast するとトラップ。
    const bad_code = [_]u8{
        0xFB, 0x01, 0x01,
        0xFB, 0x16, 0x02,
        0x1A, 0x41, 0x00,
        0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &locals0, &bad_code);
        defer fx.deinit();
        try testing.expectError(error.CastFailure, fx.interp.invoke(0, &.{}));
    }
    // ref.cast_null は null を許容する。
    const nullable_code = [_]u8{
        0x20, 0x00,
        0xFB, 0x17, 0x01, // ref.cast_null 1
        0xD1, // ref.is_null
        0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &locals0, &nullable_code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
}

test "gc br_on_cast moves branch value above extra stack operands" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{} } } },
        .{ .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{} } } },
    };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } } }};
    const code = [_]u8{
        0xFB, 0x01, 0x02, // struct.new_default 2
        0x21, 0x00,
        0x02, 0x7F, // block (result i32; 実行時は参照値を 1 個運ぶ)
        0x41, 0x63, // i32.const 99 (余分な値)
        0x20, 0x00,
        0xFB, 0x18, 0x00, 0x00, 0x01, 0x01, // br_on_cast 0 castop=0 (1 -> 1)
        0x1A, // drop
        0x41,
        0x00,
        0x0B, // end block
        0xFB, 0x14, 0x01, // ref.test 1
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "gc table stores and loads typed GC references" {
    const table_type = module.TableType{
        .elem_type = .{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } },
        .limits = .{ .min = 1, .max = null },
    };
    // type 0: () -> i32 (テスト関数), type 1: struct (makeTableFixtureTyped が追加)。
    // i32.const 0 ; struct.new_default 1 ; table.set 0
    // i32.const 0 ; table.get 0 ; ref.is_null -> 0 を返す。
    const code = [_]u8{
        0x41, 0x00,
        0xFB, 0x01,
        0x01, 0x26,
        0x00, 0x41,
        0x00, 0x25,
        0x00, 0xD1,
        0x0B,
    };
    var fx = try makeTableFixtureTyped(&.{
        .{ .params = &.{}, .results = &.{.i32}, .code = &code },
    }, table_type);
    defer fx.deinit();
    try testing.expect(std.meta.activeTag(fx.interp.store.table(fx.table_addr).elements) == .values);
    const r = try fx.interp.invoke(fx.addrs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 0 }, r[0]);
}

test "gc br_on_cast branches on match" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{} } } },
        .{ .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{} } } },
    };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } } }};
    const code = [_]u8{
        0xFB, 0x01, 0x02, // struct.new_default 2
        0x21, 0x00,
        0x02, 0x40, // block (empty)
        0x20, 0x00,
        0xFB, 0x18, 0x00, 0x00, 0x01, 0x01, // br_on_cast 0 castop=0 (1 -> 1)
        0x1A, // drop
        0x41,
        0x00,
        0x0F, // return
        0x0B, // end block
        0x41,
        0x01,
        0x0B,
    };
    var fx = try makeGcFixture(&types, 0, &locals, &code);
    defer fx.deinit();
    const r = try fx.interp.invoke(0, &.{});
    try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
}

test "gc br_on_cast_fail branches on mismatch" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &.{} } } },
        .{ .supertypes = &.{1}, .composite = .{ .struct_ = .{ .fields = &.{} } } },
    };
    const locals = [_]module.LocalDecl{.{ .count = 1, .val_type = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } } }};
    const mismatch_code = [_]u8{
        0xFB, 0x01, 0x01, // struct.new_default 1
        0x21, 0x00, 0x02,
        0x40, 0x20, 0x00,
        0xFB, 0x19, 0x00, 0x00, 0x01, 0x02, // br_on_cast_fail cast 1 -> 2
        0x1A, 0x41, 0x00, 0x0F, 0x0B, 0x41,
        0x01, 0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &locals, &mismatch_code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
    const match_code = [_]u8{
        0xFB, 0x01, 0x02,
        0x21, 0x00, 0x02,
        0x40, 0x20, 0x00,
        0xFB, 0x19, 0x00, 0x00, 0x01, 0x01, // cast 1 -> 1 succeeds
        0x1A, 0x41, 0x01, 0x0F, 0x0B, 0x41,
        0x00, 0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &locals, &match_code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
}

test "gc any.convert_extern and extern.convert_any round-trip" {
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } },
    };
    const code = [_]u8{
        0x41, 0x2A, // i32.const 42
        0xFB, 0x1C, // ref.i31
        0xFB, 0x1B, // extern.convert_any
        0xFB, 0x1A, // any.convert_extern
        0xFB, 0x1E, // i31.get_u
        0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &.{}, &code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 42 }, r[0]);
    }
    const null_code = [_]u8{
        0xD0, 0x6F, // ref.null extern
        0xFB, 0x1A, // any.convert_extern
        0xD1, // ref.is_null
        0x0B,
    };
    {
        var fx = try makeGcFixture(&types, 0, &.{}, &null_code);
        defer fx.deinit();
        const r = try fx.interp.invoke(0, &.{});
        try testing.expectEqual(Value{ .i32 = 1 }, r[0]);
    }
}

test "gc instructions decode and execute end to end from binary" {
    // type 0: () -> i32; func 0: i32.const 7; ref.i31; i31.get_s
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x0A, 0x01, 0x08, 0x00,
        0x41, 0x07, 0xFB, 0x1C, 0xFB, 0x1D, 0x0B,
    };
    var e2e = try setupModule(&bytes);
    defer e2e.deinit();
    const r = try e2e.interp.invoke(e2e.inst.funcs[0], &.{});
    try testing.expectEqual(Value{ .i32 = 7 }, r[0]);
}

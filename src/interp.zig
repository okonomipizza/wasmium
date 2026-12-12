const std = @import("std");
const instr = @import("instr.zig");
const store = @import("store.zig");
const module = @import("module.zig");
const value = @import("value.zig");
const instance = @import("instance.zig");

const Instruction = instr.Instruction;
const BlockType = instr.BlockType;
const Store = store.Store;
const Module = module.Module;
const Instance = instance.Instance;
const Value = value.Value;
const FuncAddr = store.FuncAddr;
const FunctionBody = module.FunctionBody;
const ValType = value.ValType;

pub const Error = error{
    Unreachable,
    IntegerDivideByZero,
    IntegerOverflow,
    InvalidConversionToInteger,
    /// 関数インデックスがインスタンスの func 空間を超えている。
    InvalidFuncIndex,
    /// 未実装（グローバル/メモリ/間接呼び出しは順次追加）。
    Unimplemented,
} || std.mem.Allocator.Error || instr.Error;

/// 制御スタックの 1 フレーム（block / loop / if / 関数本体）。
const Control = struct {
    kind: enum { func, block, loop, if_ },
    /// エントリ時点の値スタック高さ（分岐時の巻き戻しに使う）。
    stack_base: usize,
    /// ブロック結果の個数（MVP では 0 か 1）。
    result_arity: usize,
    /// loop はループ先頭、block/if は end の直後、func は未使用。
    cont_pc: usize,
    /// if の end 命令の index（else_ 命令がここへ飛ぶ）。それ以外は未使用。
    end_pc: usize,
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
    /// この関数を収容するインスタンスの func マッピング（call 解決用）。
    funcs: []const FuncAddr,
    /// この関数の関数フレームを積む前の controls の高さ（リターン時に戻す）。
    control_base: usize,
};

pub const Interpreter = struct {
    alloc: std.mem.Allocator,
    store: *Store,
    modules: []const *const Module,
    instances: []const *const Instance,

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
    ) Interpreter {
        return .{
            .alloc = alloc,
            .store = st,
            .modules = modules,
            .instances = instances,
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
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        self.stack.clearRetainingCapacity();
        self.controls.clearRetainingCapacity();
        self.frames.clearRetainingCapacity();

        const result_arity = self.store.func(func_addr).type.results.len;

        try self.enterFunction(a, func_addr, args);
        try self.run(a);

        return self.stack.items[self.stack.items.len - result_arity ..];
    }

    fn run(self: *Interpreter, a: std.mem.Allocator) Error!void {
        while (true) {
            if (self.pc >= self.code.len) return;
            const insn = self.code[self.pc];
            self.pc += 1;
            switch (insn) {
                .unreachable_ => return error.Unreachable,
                .nop => {},

                // control
                .block => |b| try self.pushControl(.block, b.block_type, b.end + 1, 0),
                .loop => |l| try self.pushControl(.loop, l.block_type, self.pc, 0),
                .if_ => |i| {
                    const cond = self.stack.pop().?.i32;
                    try self.pushControl(.if_, i.block_type, i.end + 1, i.end);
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
                        .loop => self.pc = c.cont_pc,
                        .block, .if_ => {},
                    }
                },
                .br => |l| {
                    if (self.doBranch(l)) return;
                },
                .br_if => |l| {
                    if (self.stack.pop().?.i32 != 0) {
                        if (self.doBranch(l)) return;
                    }
                },
                .br_table => |bt| {
                    const i = self.stack.pop().?.i32;
                    const l: u32 = if (i >= 0 and @as(usize, @intCast(i)) < bt.labels.len)
                        bt.labels[@intCast(i)]
                    else
                        bt.default;
                    if (self.doBranch(l)) return;
                },
                .return_ => {
                    if (self.doBranch(@intCast(self.controls.items.len - 1))) return;
                },
                .call => |func_idx| {
                    const funcs = self.frames.items[self.frames.items.len - 1].funcs;
                    if (func_idx >= funcs.len) return error.InvalidFuncIndex;
                    const callee = funcs[func_idx];
                    const n = self.store.func(callee).type.params.len;
                    const call_args = try self.popArgs(a, n);
                    try self.enterFunction(a, callee, call_args);
                },
                .call_indirect => return error.Unimplemented,

                // parametric
                .drop => _ = self.stack.pop(),
                .select => {
                    const c = self.stack.pop().?.i32;
                    const v2 = self.stack.pop().?;
                    const v1 = self.stack.pop().?;
                    try self.stack.append(self.alloc, if (c != 0) v1 else v2);
                },

                // variable
                .local_get => |i| try self.stack.append(self.alloc, self.locals[i]),
                .local_set => |i| self.locals[i] = self.stack.pop().?,
                .local_tee => |i| self.locals[i] = self.stack.items[self.stack.items.len - 1],
                .global_get, .global_set => return error.Unimplemented,

                // memory
                .i32_load, .i64_load, .f32_load, .f64_load,
                .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u,
                .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u,
                .i64_load32_s, .i64_load32_u,
                .i32_store, .i64_store, .f32_store, .f64_store,
                .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32,
                .memory_size, .memory_grow,
                => return error.Unimplemented,

                // constant
                .i32_const => |v| try self.stack.append(self.alloc, .{ .i32 = v }),
                .i64_const => |v| try self.stack.append(self.alloc, .{ .i64 = v }),
                .f32_const => |v| try self.stack.append(self.alloc, .{ .f32 = v }),
                .f64_const => |v| try self.stack.append(self.alloc, .{ .f64 = v }),

                // i32 comparison
                .i32_eqz => try self.push(.{ .i32 = @intFromBool(self.popI32() == 0) }),
                .i32_eq => try self.push(.{ .i32 = @intFromBool(self.popI32() == self.popI32()) }),
                .i32_ne => try self.push(.{ .i32 = @intFromBool(self.popI32() != self.popI32()) }),
                .i32_lt_s => try self.binI32Cmp(.lt),
                .i32_lt_u => try self.binI32CmpU(.lt),
                .i32_gt_s => try self.binI32Cmp(.gt),
                .i32_gt_u => try self.binI32CmpU(.gt),
                .i32_le_s => try self.binI32Cmp(.lte),
                .i32_le_u => try self.binI32CmpU(.lte),
                .i32_ge_s => try self.binI32Cmp(.gte),
                .i32_ge_u => try self.binI32CmpU(.gte),

                // i64 comparison
                .i64_eqz => try self.push(.{ .i32 = @intFromBool(self.popI64() == 0) }),
                .i64_eq => try self.push(.{ .i32 = @intFromBool(self.popI64() == self.popI64()) }),
                .i64_ne => try self.push(.{ .i32 = @intFromBool(self.popI64() != self.popI64()) }),
                .i64_lt_s => try self.binI64Cmp(.lt),
                .i64_lt_u => try self.binI64CmpU(.lt),
                .i64_gt_s => try self.binI64Cmp(.gt),
                .i64_gt_u => try self.binI64CmpU(.gt),
                .i64_le_s => try self.binI64Cmp(.lte),
                .i64_le_u => try self.binI64CmpU(.lte),
                .i64_ge_s => try self.binI64Cmp(.gte),
                .i64_ge_u => try self.binI64CmpU(.gte),

                // f32 comparison
                .f32_eq => try self.push(.{ .i32 = @intFromBool(self.popF32() == self.popF32()) }),
                .f32_ne => try self.push(.{ .i32 = @intFromBool(self.popF32() != self.popF32()) }),
                .f32_lt => try self.binF32Cmp(.lt),
                .f32_gt => try self.binF32Cmp(.gt),
                .f32_le => try self.binF32Cmp(.lte),
                .f32_ge => try self.binF32Cmp(.gte),

                // f64 comparison
                .f64_eq => try self.push(.{ .i32 = @intFromBool(self.popF64() == self.popF64()) }),
                .f64_ne => try self.push(.{ .i32 = @intFromBool(self.popF64() != self.popF64()) }),
                .f64_lt => try self.binF64Cmp(.lt),
                .f64_gt => try self.binF64Cmp(.gt),
                .f64_le => try self.binF64Cmp(.lte),
                .f64_ge => try self.binF64Cmp(.gte),

                // i32 arithmetic
                .i32_clz => try self.push(.{ .i32 = @intCast(@clz(self.popI32())) }),
                .i32_ctz => try self.push(.{ .i32 = @intCast(@ctz(self.popI32())) }),
                .i32_popcnt => try self.push(.{ .i32 = @popCount(self.popI32()) }),
                .i32_add => try self.binI32(.{ .add = true }),
                .i32_sub => try self.binI32(.{ .sub = true }),
                .i32_mul => try self.binI32(.{ .mul = true }),
                .i32_div_s => try self.divI32(true),
                .i32_div_u => try self.divI32(false),
                .i32_rem_s => try self.remI32(true),
                .i32_rem_u => try self.remI32(false),
                .i32_and => try self.binI32(.{ .and_ = true }),
                .i32_or => try self.binI32(.{ .or_ = true }),
                .i32_xor => try self.binI32(.{ .xor = true }),
                .i32_shl => try self.shiftI32(.shl),
                .i32_shr_s => try self.shiftI32(.shr_s),
                .i32_shr_u => try self.shiftI32(.shr_u),
                .i32_rotl => try self.rotI32(.rotl),
                .i32_rotr => try self.rotI32(.rotr),

                // i64 arithmetic
                .i64_clz => try self.push(.{ .i64 = @intCast(@clz(self.popI64())) }),
                .i64_ctz => try self.push(.{ .i64 = @intCast(@ctz(self.popI64())) }),
                .i64_popcnt => try self.push(.{ .i64 = @popCount(self.popI64()) }),
                .i64_add => try self.binI64(.{ .add = true }),
                .i64_sub => try self.binI64(.{ .sub = true }),
                .i64_mul => try self.binI64(.{ .mul = true }),
                .i64_div_s => try self.divI64(true),
                .i64_div_u => try self.divI64(false),
                .i64_rem_s => try self.remI64(true),
                .i64_rem_u => try self.remI64(false),
                .i64_and => try self.binI64(.{ .and_ = true }),
                .i64_or => try self.binI64(.{ .or_ = true }),
                .i64_xor => try self.binI64(.{ .xor = true }),
                .i64_shl => try self.shiftI64(.shl),
                .i64_shr_s => try self.shiftI64(.shr_s),
                .i64_shr_u => try self.shiftI64(.shr_u),
                .i64_rotl => try self.rotI64(.rotl),
                .i64_rotr => try self.rotI64(.rotr),

                // f32 arithmetic
                .f32_abs => try self.push(.{ .f32 = @abs(self.popF32()) }),
                .f32_neg => try self.push(.{ .f32 = -self.popF32() }),
                .f32_ceil => try self.push(.{ .f32 = @ceil(self.popF32()) }),
                .f32_floor => try self.push(.{ .f32 = @floor(self.popF32()) }),
                .f32_trunc => try self.push(.{ .f32 = @trunc(self.popF32()) }),
                .f32_nearest => try self.push(.{ .f32 = roundEven(f32, self.popF32()) }),
                .f32_sqrt => try self.push(.{ .f32 = @sqrt(self.popF32()) }),
                .f32_add => try self.binF32(.add),
                .f32_sub => try self.binF32(.sub),
                .f32_mul => try self.binF32(.mul),
                .f32_div => try self.binF32(.div),
                .f32_min => try self.binF32MinMax(.min),
                .f32_max => try self.binF32MinMax(.max),
                .f32_copysign => try self.binF32(.copysign),

                // f64 arithmetic
                .f64_abs => try self.push(.{ .f64 = @abs(self.popF64()) }),
                .f64_neg => try self.push(.{ .f64 = -self.popF64() }),
                .f64_ceil => try self.push(.{ .f64 = @ceil(self.popF64()) }),
                .f64_floor => try self.push(.{ .f64 = @floor(self.popF64()) }),
                .f64_trunc => try self.push(.{ .f64 = @trunc(self.popF64()) }),
                .f64_nearest => try self.push(.{ .f64 = roundEven(f64, self.popF64()) }),
                .f64_sqrt => try self.push(.{ .f64 = @sqrt(self.popF64()) }),
                .f64_add => try self.binF64(.add),
                .f64_sub => try self.binF64(.sub),
                .f64_mul => try self.binF64(.mul),
                .f64_div => try self.binF64(.div),
                .f64_min => try self.binF64MinMax(.min),
                .f64_max => try self.binF64MinMax(.max),
                .f64_copysign => try self.binF64(.copysign),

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
            }
        }
    }

    // ---- ヘルパー ----

    fn pushControl(self: *Interpreter, kind: @FieldType(Control, "kind"), bt: BlockType, cont_pc: usize, end_pc: usize) Error!void {
        const arity = blockArity(bt);
        try self.controls.append(self.alloc, .{
            .kind = kind,
            // MVP のブロックは入力を持たない。エントリ時点の値スタック高さが
            // 分岐時の「接頭部」（ブロック外側の値）になる。
            .stack_base = self.stack.items.len,
            .result_arity = arity,
            .cont_pc = cont_pc,
            .end_pc = end_pc,
        });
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
                const funcs = self.instances[w.module].funcs;
                try self.pushFrame(code, locals, funcs, func.type.results.len);
            },
            .host => return error.Unimplemented,
        }
    }

    fn pushFrame(self: *Interpreter, code: []const Instruction, locals: []Value, funcs: []const FuncAddr, result_arity: usize) Error!void {
        const ret_pc = self.pc;
        const control_base = self.controls.items.len;
        try self.frames.append(self.alloc, .{
            .code = code,
            .locals = locals,
            .ret_pc = ret_pc,
            .funcs = funcs,
            .control_base = control_base,
        });
        try self.controls.append(self.alloc, .{
            .kind = .func,
            .stack_base = self.stack.items.len,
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

    /// 分岐を実行し、関数リターンなら呼び出し元へ復帰する。
    /// invoke 全体が完了したら true を返す。
    fn doBranch(self: *Interpreter, depth: u32) bool {
        if (self.branch(depth)) return self.leaveFunction();
        return false;
    }

    /// ラベル深度 depth への分岐。関数リターンなら true を返す。
    fn branch(self: *Interpreter, depth: u32) bool {
        const target_idx = self.controls.items.len - 1 - depth;
        const target = self.controls.items[target_idx];
        self.stack.items.len = target.stack_base + target.result_arity;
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
    fn popF32(self: *Interpreter) f32 {
        return self.stack.pop().?.f32;
    }
    fn popF64(self: *Interpreter) f64 {
        return self.stack.pop().?.f64;
    }

    const Cmp = enum { lt, gt, lte, gte };

    fn binI32Cmp(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        const r = switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binI32CmpU(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        const r = switch (op) {
            .lt => @as(u32, @bitCast(a)) < @as(u32, @bitCast(b)),
            .gt => @as(u32, @bitCast(a)) > @as(u32, @bitCast(b)),
            .lte => @as(u32, @bitCast(a)) <= @as(u32, @bitCast(b)),
            .gte => @as(u32, @bitCast(a)) >= @as(u32, @bitCast(b)),
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binI64Cmp(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        const r = switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binI64CmpU(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        const r = switch (op) {
            .lt => @as(u64, @bitCast(a)) < @as(u64, @bitCast(b)),
            .gt => @as(u64, @bitCast(a)) > @as(u64, @bitCast(b)),
            .lte => @as(u64, @bitCast(a)) <= @as(u64, @bitCast(b)),
            .gte => @as(u64, @bitCast(a)) >= @as(u64, @bitCast(b)),
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binF32Cmp(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popF32();
        const a = self.popF32();
        const r = switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }
    fn binF64Cmp(self: *Interpreter, op: Cmp) Error!void {
        const b = self.popF64();
        const a = self.popF64();
        const r = switch (op) {
            .lt => a < b,
            .gt => a > b,
            .lte => a <= b,
            .gte => a >= b,
        };
        try self.push(.{ .i32 = @intFromBool(r) });
    }

    const I32Op = struct { add: bool = false, sub: bool = false, mul: bool = false, and_: bool = false, or_: bool = false, xor: bool = false };
    fn binI32(self: *Interpreter, op: I32Op) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        const r = if (op.add) a +% b else if (op.sub) a -% b else if (op.mul) a *% b else if (op.and_) a & b else if (op.or_) a | b else a ^ b;
        try self.push(.{ .i32 = r });
    }
    const I64Op = struct { add: bool = false, sub: bool = false, mul: bool = false, and_: bool = false, or_: bool = false, xor: bool = false };
    fn binI64(self: *Interpreter, op: I64Op) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        const r = if (op.add) a +% b else if (op.sub) a -% b else if (op.mul) a *% b else if (op.and_) a & b else if (op.or_) a | b else a ^ b;
        try self.push(.{ .i64 = r });
    }

    fn divI32(self: *Interpreter, signed: bool) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        if (signed) {
            if (b == 0) return error.IntegerDivideByZero;
            if (a == std.math.minInt(i32) and b == -1) return error.IntegerOverflow;
            try self.push(.{ .i32 = @divTrunc(a, b) });
        } else {
            if (b == 0) return error.IntegerDivideByZero;
            const r = @divTrunc(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
            try self.push(.{ .i32 = @bitCast(r) });
        }
    }
    fn divI64(self: *Interpreter, signed: bool) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        if (signed) {
            if (b == 0) return error.IntegerDivideByZero;
            if (a == std.math.minInt(i64) and b == -1) return error.IntegerOverflow;
            try self.push(.{ .i64 = @divTrunc(a, b) });
        } else {
            if (b == 0) return error.IntegerDivideByZero;
            const r = @divTrunc(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
            try self.push(.{ .i64 = @bitCast(r) });
        }
    }
    fn remI32(self: *Interpreter, signed: bool) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        if (b == 0) return error.IntegerDivideByZero;
        if (signed) {
            try self.push(.{ .i32 = @rem(a, b) });
        } else {
            const r = @rem(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
            try self.push(.{ .i32 = @bitCast(r) });
        }
    }
    fn remI64(self: *Interpreter, signed: bool) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        if (b == 0) return error.IntegerDivideByZero;
        if (signed) {
            try self.push(.{ .i64 = @rem(a, b) });
        } else {
            const r = @rem(@as(u64, @bitCast(a)), @as(u64, @bitCast(b)));
            try self.push(.{ .i64 = @bitCast(r) });
        }
    }

    const Shift = enum { shl, shr_s, shr_u };
    fn shiftI32(self: *Interpreter, op: Shift) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        const s: u5 = @truncate(@as(u32, @bitCast(b)));
        const r = switch (op) {
            .shl => a << s,
            .shr_s => a >> s,
            .shr_u => @as(i32, @bitCast(@as(u32, @bitCast(a)) >> s)),
        };
        try self.push(.{ .i32 = r });
    }
    fn shiftI64(self: *Interpreter, op: Shift) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        const s: u6 = @truncate(@as(u64, @bitCast(b)));
        const r = switch (op) {
            .shl => a << s,
            .shr_s => a >> s,
            .shr_u => @as(i64, @bitCast(@as(u64, @bitCast(a)) >> s)),
        };
        try self.push(.{ .i64 = r });
    }

    const Rot = enum { rotl, rotr };
    fn rotI32(self: *Interpreter, op: Rot) Error!void {
        const b = self.popI32();
        const a = self.popI32();
        const s: u5 = @truncate(@as(u32, @bitCast(b)));
        const r = switch (op) {
            .rotl => std.math.rotl(u32, @bitCast(a), s),
            .rotr => std.math.rotr(u32, @bitCast(a), s),
        };
        try self.push(.{ .i32 = @bitCast(r) });
    }
    fn rotI64(self: *Interpreter, op: Rot) Error!void {
        const b = self.popI64();
        const a = self.popI64();
        const s: u6 = @truncate(@as(u64, @bitCast(b)));
        const r = switch (op) {
            .rotl => std.math.rotl(u64, @bitCast(a), s),
            .rotr => std.math.rotr(u64, @bitCast(a), s),
        };
        try self.push(.{ .i64 = @bitCast(r) });
    }

    const FOp = enum { add, sub, mul, div, copysign };
    fn binF32(self: *Interpreter, op: FOp) Error!void {
        const b = self.popF32();
        const a = self.popF32();
        const r = switch (op) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            .div => a / b,
            .copysign => std.math.copysign(a, b),
        };
        try self.push(.{ .f32 = r });
    }
    fn binF64(self: *Interpreter, op: FOp) Error!void {
        const b = self.popF64();
        const a = self.popF64();
        const r = switch (op) {
            .add => a + b,
            .sub => a - b,
            .mul => a * b,
            .div => a / b,
            .copysign => std.math.copysign(a, b),
        };
        try self.push(.{ .f64 = r });
    }

    fn binF32MinMax(self: *Interpreter, comptime which: enum { min, max }) Error!void {
        const b = self.popF32();
        const a = self.popF32();
        try self.push(.{ .f32 = if (which == .min) fmin(f32, a, b) else fmax(f32, a, b) });
    }
    fn binF64MinMax(self: *Interpreter, comptime which: enum { min, max }) Error!void {
        const b = self.popF64();
        const a = self.popF64();
        try self.push(.{ .f64 = if (which == .min) fmin(f64, a, b) else fmax(f64, a, b) });
    }
};

// ---- 自由関数 ----

fn blockArity(bt: BlockType) usize {
    return switch (bt) {
        .empty => 0,
        .value => 1,
    };
}

fn zeroValue(t: ValType) Value {
    return switch (t) {
        .i32 => .{ .i32 = 0 },
        .i64 => .{ .i64 = 0 },
        .f32 => .{ .f32 = 0 },
        .f64 => .{ .f64 = 0 },
    };
}

fn expandLocals(a: std.mem.Allocator, body: FunctionBody, args: []const Value) ![]Value {
    var total: usize = args.len;
    for (body.locals) |d| total += d.count;
    const locals = try a.alloc(Value, total);
    for (args, 0..) |p, i| locals[i] = p;
    var idx = args.len;
    for (body.locals) |d| {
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
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const b: u8 = @truncate(@as(U, @bitCast(v)));
    return @as(i8, @bitCast(b));
}
fn sext16(comptime T: type, v: T) T {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
    const b: u16 = @truncate(@as(U, @bitCast(v)));
    return @as(i16, @bitCast(b));
}
fn sext32(comptime T: type, v: T) T {
    const U = std.meta.Int(.unsigned, @bitSizeOf(T));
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

// ---- テスト ----

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    interp: Interpreter,

    fn deinit(self: *Fixture) void {
        self.interp.deinit();
        self.arena.deinit();
    }
};

fn makeFixture(comptime params: []const ValType, comptime results: []const ValType, locals: []const module.LocalDecl, code: []const u8) !Fixture {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const ft = module.FuncType{ .params = params, .results = results };

    const st = try a.create(Store);
    st.* = Store.init(a);
    const func_addr = try st.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });

    // Module の各スライスとバッキング配列はすべて arena に確保し、
    // makeFixture が返った後も有効なままにする（スタックローカルの
    // `&.{}` リテラルはダングリングになるため）。
    const types = try a.alloc(module.FuncType, 1);
    types[0] = ft;
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const bodies = try a.alloc(FunctionBody, 1);
    bodies[0] = .{ .locals = locals, .code = code };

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
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    // Interpreter の永続状態（スタック・制御スタック）は arena ではなく
    // 安定したアロケータから確保する（arena を値返しすると allocator が
    // ダングリングになるため）。
    const interp = Interpreter.init(testing.allocator, st, modules, instances);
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
    //   local.get 0 ; if (empty) i32.const 1 else i32.const 2 end)
    const code = [_]u8{ 0x20, 0x00, 0x04, 0x40, 0x41, 0x01, 0x05, 0x41, 0x02, 0x0B, 0x0B };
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
        0x02, 0x40,
        0x03, 0x40,
        0x20, 0x00, 0x41, 0x01, 0x6A, 0x21, 0x00,
        0x20, 0x00, 0x41, 0x05, 0x46, 0x0D, 0x01,
        0x0C, 0x00,
        0x0B, 0x0B,
        0x20, 0x00,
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

// ---- call のテスト（複数関数のモジュールを構築）----

const CallFixture = struct {
    arena: std.heap.ArenaAllocator,
    interp: Interpreter,
    addrs: []const FuncAddr,

    fn deinit(self: *CallFixture) void {
        self.interp.deinit();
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
    st.* = Store.init(a);
    const addrs = try a.alloc(FuncAddr, n);
    const types = try a.alloc(module.FuncType, n);
    const funcs = try a.alloc(u32, n);
    const bodies = try a.alloc(FunctionBody, n);
    for (0..n) |i| {
        const ft = module.FuncType{ .params = specs[i].params, .results = specs[i].results };
        types[i] = ft;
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
    };
    const modules = try a.alloc(*const Module, 1);
    modules[0] = m;

    const inst = try a.create(Instance);
    inst.* = .{
        .funcs = addrs,
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
    };
    const instances = try a.alloc(*const Instance, 1);
    instances[0] = inst;

    const interp = Interpreter.init(testing.allocator, st, modules, instances);
    return .{ .arena = arena, .interp = interp, .addrs = addrs };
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

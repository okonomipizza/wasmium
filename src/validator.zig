//! モジュール検証（issue 0006）。
//!
//! デコード済みの `Module` を信頼できない入力として検証する。主な検査:
//! - セクション間の整合: 型・関数・テーブル・メモリ・グローバル・タグ・
//!   要素/データセグメント・エクスポート/スタートのインデックス範囲と種類。
//! - 関数本体のスタック型検証: 制御フレーム（block/loop/if/try_table）の
//!   パラメータ/結果、`br` 系のラベル深さ、オペランド型、local/global の型、
//!   メモリ/テーブル/データ/要素アクセスのインデックス、`call`/`call_indirect`
//!   の型、例外ハンドラのラベル。
//!
//! 未対応の一部命令（GC の一部・SIMD の一部）はインデックス範囲のみ確認して
//! 型の厳密な検証は行わない（安全側で拒否ではなく許容）。検証に失敗した
//! モジュールは `Engine.load` が `error.ValidationFailed` 系で拒否する。

const std = @import("std");
const module = @import("module.zig");
const instr = @import("instr.zig");
const value = @import("value.zig");
const reader = @import("reader.zig");

const Module = module.Module;
const Instruction = instr.Instruction;
const ValType = value.ValType;
const FuncType = module.FuncType;

pub const Error = error{
    /// 型セクションの不正。
    InvalidType,
    /// インポートの種類・型が不正。
    InvalidImport,
    /// 関数・テーブル・メモリ・グローバル・タグ・要素・データ・エクスポート・
    /// スタートのインデックスや種類が不正。
    InvalidIndex,
    /// 関数本体の型チェックに失敗（オペランド型不一致・スタック不足・末尾の
    /// 結果型不一致）。
    TypeMismatch,
    /// ブロック/br のラベル深さなど、制御構造が不正。
    InvalidControl,
    /// 命令の即値（インデックス・型）が不正。
    InvalidImmediate,
    /// デコードできない命令列。
    InvalidCode,
} || std.mem.Allocator.Error;

/// 検証コンテキスト。`alloc` は作業用の一時確保に使う。
pub const Validator = struct {
    alloc: std.mem.Allocator,
    m: *const Module,
    /// インポートを除いた定義関数の型を先に解決したもの（関数 index → 型）。
    func_types: std.ArrayList(FuncType) = .empty,
    global_types: std.ArrayList(module.GlobalType) = .empty,
    tag_params: std.ArrayList([]const ValType) = .empty,
    /// グローバル/テーブル/メモリ/タグの総数（インポート + 定義）。
    num_funcs: u32 = 0,
    imported_funcs: u32 = 0,
    num_memories: u32 = 0,
    num_tables: u32 = 0,
    num_globals: u32 = 0,
    num_tags: u32 = 0,

    pub fn deinit(self: *Validator) void {
        self.func_types.deinit(self.alloc);
        self.global_types.deinit(self.alloc);
        self.tag_params.deinit(self.alloc);
    }

    pub fn validateModule(self: *Validator) Error!void {
        try self.checkTypes();
        try self.checkSectionIndices();
        try self.checkFuncBodyIndices();
        try self.checkExports();
        try self.checkStart();
        try self.checkElemData();
    }

    /// 型セクション: 型インデックス範囲・サブタイプ宣言の基本的な健全性。
    fn checkTypes(self: *Validator) Error!void {
        const m = self.m;
        if (m.rec_groups.len != 0) {
            var covered: u32 = 0;
            for (m.rec_groups) |g| {
                if (g.start != covered) return error.InvalidType;
                if (g.count == 0) return error.InvalidType;
                if (@as(u64, g.start) + g.count > m.types.len) return error.InvalidType;
                covered += g.count;
            }
            if (covered != m.types.len) return error.InvalidType;
        }
        for (m.types) |st| {
            if (!typeRefsValid(st, m.types.len)) return error.InvalidType;
        }
    }

    /// セクション間のインデックス（インポート/関数/テーブル/メモリ/グローバル/
    /// タグ）と関数型の解決。
    fn checkSectionIndices(self: *Validator) Error!void {
        const m = self.m;
        // imports
        for (m.imports) |imp| {
            switch (imp.desc) {
                .func => |ti| {
                    if (ti >= m.types.len) return error.InvalidIndex;
                    if (!m.types[ti].isFunc()) return error.InvalidImport;
                    const ft = m.funcType(ti) orelse return error.InvalidIndex;
                    try self.func_types.append(self.alloc, ft);
                    self.num_funcs += 1;
                    self.imported_funcs += 1;
                },
                .table => |tt| {
                    if (!valueTypeRefsValid(tt.elem_type, m.types.len)) return error.InvalidType;
                    self.num_tables += 1;
                },
                .mem => |mt| {
                    if (mt.limits.max) |mx| if (mx < mt.limits.min) return error.InvalidImport;
                    self.num_memories += 1;
                },
                .global => |gt| {
                    if (!valueTypeRefsValid(gt.val_type, m.types.len)) return error.InvalidType;
                    try self.global_types.append(self.alloc, gt);
                    self.num_globals += 1;
                },
                .tag => |ti| {
                    if (ti >= m.types.len) return error.InvalidIndex;
                    const ft = m.funcType(ti) orelse return error.InvalidImport;
                    if (ft.results.len != 0) return error.InvalidImport;
                    try self.tag_params.append(self.alloc, ft.params);
                    self.num_tags += 1;
                },
            }
        }
        // defined funcs
        for (m.funcs) |ti| {
            if (ti >= m.types.len) return error.InvalidIndex;
            if (!m.types[ti].isFunc()) return error.InvalidIndex;
            const ft = m.funcType(ti) orelse return error.InvalidIndex;
            try self.func_types.append(self.alloc, ft);
            self.num_funcs += 1;
        }
        // defined tables
        for (m.tables) |tt| {
            if (!valueTypeRefsValid(tt.elem_type, m.types.len)) return error.InvalidType;
            if (tt.limits.max) |mx| if (mx < tt.limits.min) return error.InvalidImport;
            self.num_tables += 1;
        }
        // defined memories
        for (m.mems) |mt| {
            if (mt.limits.max) |mx| if (mx < mt.limits.min) return error.InvalidImport;
            self.num_memories += 1;
        }
        // defined globals
        for (m.globals) |g| {
            if (!valueTypeRefsValid(g.type.val_type, m.types.len)) return error.InvalidType;
            try self.global_types.append(self.alloc, g.type);
            self.num_globals += 1;
        }
        // defined tags
        for (m.tags) |tt| {
            for (tt.params) |p| if (!valueTypeRefsValid(p, m.types.len)) return error.InvalidType;
            try self.tag_params.append(self.alloc, tt.params);
            self.num_tags += 1;
        }
        if (m.bodies.len != m.funcs.len) return error.InvalidCode;
        // data count
        if (m.data_count) |dc| if (dc != m.data.len) return error.InvalidIndex;
    }

    /// 関数本体の即値（インデックス）を確認し、本体を型検証する。
    fn checkFuncBodyIndices(self: *Validator) Error!void {
        const m = self.m;
        for (m.bodies, 0..) |body, i| {
            const func_idx: u32 = @intCast(self.imported_funcs + i);
            // 関数 index -> 型は func_types[i]（インポートを先頭に持つ）。
            var fv = try FuncValidator.init(self, func_idx, body);
            defer fv.deinit();
            try fv.validate();
        }
    }

    fn checkExports(self: *Validator) Error!void {
        const m = self.m;
        for (m.exports) |e| {
            switch (e.desc) {
                .func => |idx| if (idx >= self.num_funcs) return error.InvalidIndex,
                .table => |idx| if (idx >= self.num_tables) return error.InvalidIndex,
                .mem => |idx| if (idx >= self.num_memories) return error.InvalidIndex,
                .global => |idx| if (idx >= self.num_globals) return error.InvalidIndex,
                .tag => |idx| if (idx >= self.num_tags) return error.InvalidIndex,
            }
        }
    }

    fn checkStart(self: *Validator) Error!void {
        const m = self.m;
        if (m.start) |s| {
            if (s >= self.num_funcs) return error.InvalidIndex;
            const ft = self.func_types.items[s];
            if (ft.params.len != 0 or ft.results.len != 0) return error.InvalidIndex;
        }
    }

    fn checkElemData(self: *Validator) Error!void {
        const m = self.m;
        for (m.elems) |el| {
            switch (el.init) {
                .funcs => |fs| for (fs) |fi| {
                    if (fi >= self.num_funcs) return error.InvalidIndex;
                },
                .exprs => |es| for (es) |expr| {
                    _ = expr;
                },
            }
            if (el.mode != .active) continue;
            if (el.mode == .active) {
                if (el.table_idx >= self.num_tables) return error.InvalidIndex;
            }
        }
        for (m.data) |d| {
            if (d.mode == .active) {
                if (d.mem_idx >= self.num_memories) return error.InvalidIndex;
            }
        }
    }
};

fn typeRefsValid(st: module.SubType, num_types: usize) bool {
    if (st.composite != .func) return true;
    const ft = st.composite.func;
    for (ft.params) |p| if (!valueTypeRefsValid(p, num_types)) return false;
    for (ft.results) |r| if (!valueTypeRefsValid(r, num_types)) return false;
    return true;
}

fn valueTypeRefsValid(vt: ValType, num_types: usize) bool {
    return switch (vt) {
        .ref => |r| switch (r.heap_type) {
            .type_idx => |ti| ti < num_types,
            else => true,
        },
        else => true,
    };
}

/// 1 関数のスタック型検証器。制御フレームスタックを使う。
const FuncValidator = struct {
    parent: *Validator,
    func_idx: u32,
    body: module.FunctionBody,
    /// 関数の型空間（parent.m.types）。
    types: []const module.SubType,
    m: *const Module,
    local_types: std.ArrayList(ValType) = .empty,
    /// 値スタック。型は `ValType`（多値を扱う）。
    stack: std.ArrayList(ValType) = .empty,
    /// 制御フレーム。
    controls: std.ArrayList(Frame) = .empty,
    ok: bool = true,

    const Frame = struct {
        kind: enum { func, block, loop, if_, try_table },
        params: []const ValType,
        results: []const ValType,
        /// フレーム開始時の値スタックの高さ（params を含まない）。
        base: usize,
        /// このフレームのラベルに分岐する際の型（loop は params、他は results）。
        branch_types: []const ValType,
        /// else を期待している if フレームか。
        seen_else: bool = false,
        /// 到達不能か（unreachable / br などの後）。
        unreachable_: bool = false,
    };

    fn init(v: *Validator, func_idx: u32, body: module.FunctionBody) Error!FuncValidator {
        var fv = FuncValidator{
            .parent = v,
            .func_idx = func_idx,
            .body = body,
            .types = v.m.types,
            .m = v.m,
        };
        errdefer fv.deinit();
        const ft = v.func_types.items[func_idx];
        // locals = params + body.locals
        try fv.local_types.appendSlice(fv.alloc(), ft.params);
        for (body.locals) |l| {
            var k: usize = 0;
            while (k < l.count) : (k += 1) try fv.local_types.append(fv.alloc(), l.val_type);
        }
        return fv;
    }

    fn alloc(self: *FuncValidator) std.mem.Allocator {
        return self.parent.alloc;
    }

    fn deinit(self: *FuncValidator) void {
        self.local_types.deinit(self.alloc());
        self.stack.deinit(self.alloc());
        self.controls.deinit(self.alloc());
    }

    fn validate(self: *FuncValidator) Error!void {
        const ft = self.parent.func_types.items[self.func_idx];
        // 関数フレーム: パラメータはローカルであり値スタックには載らない。
        try self.controls.append(self.alloc(), .{
            .kind = .func,
            .params = &.{},
            .results = ft.results,
            .base = 0,
            .branch_types = ft.results,
        });
        const code = instr.decode(self.alloc(), self.body.code) catch return error.InvalidCode;
        defer self.alloc().free(code);

        for (code) |insn| {
            try self.step(insn);
        }
        // 本体最後の `end`（func フレームの終端）で controls は空になる。
        // （end 命令が無い場合は残る → 不正。）
        if (self.controls.items.len != 0) return error.InvalidControl;
        if (self.stack.items.len != ft.results.len) return error.TypeMismatch;
        _ = &self.m;
    }

    fn pushVal(self: *FuncValidator, t: ValType) Error!void {
        try self.stack.append(self.alloc(), t);
    }

    fn pushMany(self: *FuncValidator, ts: []const ValType) Error!void {
        try self.stack.appendSlice(self.alloc(), ts);
    }

    fn popVal(self: *FuncValidator) Error!ValType {
        const frame = self.current();
        if (self.stack.items.len <= frame.base) {
            if (frame.unreachable_) return error.TypeMismatch; // polymorphic; treat as mismatch
            return error.TypeMismatch;
        }
        return self.stack.pop().?;
    }

    fn popExpect(self: *FuncValidator, expect: ValType) Error!void {
        const got = try self.popVal();
        if (!got.eql(expect)) {
            // GC/reference subtyping の簡易: 参照同士は許容。
            if (got.isRef() and expect.isRef()) return;
            return error.TypeMismatch;
        }
    }

    fn popMany(self: *FuncValidator, ts: []const ValType) Error!void {
        var i = ts.len;
        while (i > 0) {
            i -= 1;
            try self.popExpect(ts[i]);
        }
    }

    fn current(self: *FuncValidator) *Frame {
        return &self.controls.items[self.controls.items.len - 1];
    }

    fn pushFrame(self: *FuncValidator, kind: @TypeOf(@as(Frame, undefined).kind), params: []const ValType, results: []const ValType, branch: ?[]const ValType) Error!void {
        // 呼び出し側が params をスタックに積んでいる前提。
        const base = self.stack.items.len - params.len;
        try self.controls.append(self.alloc(), .{
            .kind = kind,
            .params = params,
            .results = results,
            .base = base,
            .branch_types = branch orelse results,
        });
    }

    fn endFrame(self: *FuncValidator) Error!void {
        const frame = self.current().*;
        // 結果型をチェック
        try self.popMany(frame.results);
        self.stack.items.len = frame.base;
        if (self.controls.items.len > 0) _ = self.controls.pop();
        try self.pushMany(frame.results);
    }

    fn blockSig(self: *FuncValidator, bt: instr.BlockType) Error!FuncType {
        return switch (bt) {
            .empty => .{ .params = &.{}, .results = &.{} },
            .value => |v| .{ .params = &.{}, .results = try self.oneType(v) },
            .type_idx => |ti| blk: {
                if (ti >= self.types.len) return error.InvalidImmediate;
                break :blk self.m.funcType(ti) orelse return error.InvalidImmediate;
            },
        };
    }

    fn oneType(self: *FuncValidator, v: ValType) Error![]const ValType {
        const buf = try self.alloc().alloc(ValType, 1);
        buf[0] = v;
        return buf;
    }

    fn labelTypes(self: *FuncValidator, depth: u32) Error![]const ValType {
        if (depth >= self.controls.items.len) return error.InvalidControl;
        const idx = self.controls.items.len - 1 - depth;
        return self.controls.items[idx].branch_types;
    }

    /// 1 命令分の型チェック。
    fn step(self: *FuncValidator, insn: Instruction) Error!void {
        switch (insn) {
            .unreachable_ => {
                self.markUnreachable();
            },
            .nop => {},
            .block => |b| {
                const sig = try self.blockSig(b.block_type);
                try self.popMany(sig.params);
                try self.pushFrame(.block, sig.params, sig.results, null);
                try self.pushMany(sig.params);
            },
            .loop => |l| {
                const sig = try self.blockSig(l.block_type);
                try self.popMany(sig.params);
                try self.pushFrame(.loop, sig.params, sig.results, sig.params);
                try self.pushMany(sig.params);
            },
            .if_ => |i| {
                try self.popExpect(.i32);
                const sig = try self.blockSig(i.block_type);
                try self.popMany(sig.params);
                try self.pushFrame(.if_, sig.params, sig.results, null);
                try self.pushMany(sig.params);
            },
            .else_ => {
                const frame = self.current();
                if (frame.kind != .if_ or frame.seen_else) return error.InvalidControl;
                const results = frame.results;
                const base = frame.base;
                try self.popMany(results);
                self.stack.items.len = base;
                frame.seen_else = true;
                frame.unreachable_ = false;
                try self.pushMany(frame.params);
            },
            .end => {
                if (self.controls.items.len == 0) return error.InvalidControl;
                const frame = self.current();
                if (frame.kind == .if_ and !frame.seen_else) {
                    // if without else: params must equal results
                    if (frame.params.len != frame.results.len) return error.TypeMismatch;
                    for (frame.params, frame.results) |p, r| if (!p.eql(r)) return error.TypeMismatch;
                }
                try self.endFrame();
            },
            .br => |l| {
                const lt = try self.labelTypes(l);
                try self.popMany(lt);
                self.markUnreachable();
            },
            .br_if => |l| {
                try self.popExpect(.i32);
                const lt = try self.labelTypes(l);
                try self.popMany(lt);
                try self.pushMany(lt);
            },
            .br_table => |bt| {
                try self.popExpect(.i32);
                // 全てのラベルの型が一致すること（簡易: デフォルトと照合）。
                const def = try self.labelTypes(bt.default);
                for (bt.labels) |l| {
                    const lt = try self.labelTypes(l);
                    if (lt.len != def.len) return error.TypeMismatch;
                }
                try self.popMany(def);
                self.markUnreachable();
            },
            .return_ => {
                const ft = self.parent.func_types.items[self.func_idx];
                try self.popMany(ft.results);
                self.markUnreachable();
            },
            .call => |fi| {
                if (fi >= self.parent.num_funcs) return error.InvalidImmediate;
                const ft = self.parent.func_types.items[fi];
                try self.popMany(ft.params);
                try self.pushMany(ft.results);
            },
            .call_indirect => |ci| {
                try self.checkTableIndex(ci.table_idx);
                const ft = self.m.funcType(ci.type_idx) orelse return error.InvalidImmediate;
                try self.popExpect(self.tableIndexType(ci.table_idx));
                try self.popMany(ft.params);
                try self.pushMany(ft.results);
                _ = &ft;
            },
            .return_call => |fi| {
                if (fi >= self.parent.num_funcs) return error.InvalidImmediate;
                const ft = self.parent.func_types.items[fi];
                const cur = self.parent.func_types.items[self.func_idx];
                if (ft.results.len != cur.results.len) return error.TypeMismatch;
                try self.popMany(ft.params);
                self.markUnreachable();
            },
            .return_call_indirect => |ci| {
                try self.checkTableIndex(ci.table_idx);
                const ft = self.m.funcType(ci.type_idx) orelse return error.InvalidImmediate;
                try self.popExpect(self.tableIndexType(ci.table_idx));
                try self.popMany(ft.params);
                const cur = self.parent.func_types.items[self.func_idx];
                if (ft.results.len != cur.results.len) return error.TypeMismatch;
                self.markUnreachable();
            },
            .call_ref => |ti| {
                if (ti >= self.types.len) return error.InvalidImmediate;
                const ft = self.m.funcType(ti) orelse return error.InvalidImmediate;
                _ = try self.popVal(); // funcref
                try self.popMany(ft.params);
                try self.pushMany(ft.results);
            },
            .return_call_ref => |ti| {
                if (ti >= self.types.len) return error.InvalidImmediate;
                const ft = self.m.funcType(ti) orelse return error.InvalidImmediate;
                _ = try self.popVal();
                try self.popMany(ft.params);
                const cur = self.parent.func_types.items[self.func_idx];
                if (ft.results.len != cur.results.len) return error.TypeMismatch;
                self.markUnreachable();
            },
            .throw => |ti| {
                if (ti >= self.parent.num_tags) return error.InvalidImmediate;
                // タグのパラメータは tag 定義/インポートから取る。
                const params = self.tagParams(ti) orelse return error.InvalidImmediate;
                try self.popMany(params);
                self.markUnreachable();
            },
            .throw_ref => {
                try self.popExpect(.{ .ref = .{ .nullable = false, .heap_type = .exn } });
                self.markUnreachable();
            },
            .try_table => |tt| {
                const sig = try self.blockSig(tt.block_type);
                try self.popMany(sig.params);
                try self.pushFrame(.try_table, sig.params, sig.results, null);
                try self.pushMany(sig.params);
                // catch のラベルは try_table の外側（現在のフレーム数を超える）
                const depth = self.controls.items.len;
                for (tt.catches) |c| {
                    if (c.kind != .catch_all and c.kind != .catch_all_ref) {
                        if (c.tag >= self.parent.num_tags) return error.InvalidImmediate;
                    }
                    if (c.label >= depth) return error.InvalidControl;
                }
            },
            .drop => {
                _ = try self.popVal();
            },
            .select => {
                try self.popExpect(.i32);
                const t2 = try self.popVal();
                const t1 = try self.popVal();
                if (!isNumeric(t1) or !isNumeric(t2)) return error.TypeMismatch;
                if (!t1.eql(t2)) return error.TypeMismatch;
                try self.pushVal(t1);
            },
            .select_t => |t| {
                try self.popExpect(.i32);
                try self.popExpect(t);
                try self.popExpect(t);
                try self.pushVal(t);
            },
            .ref_null => |ht| {
                try self.pushVal(.{ .ref = .{ .nullable = true, .heap_type = ht } });
            },
            .ref_is_null => {
                const t = try self.popVal();
                if (!t.isRef()) return error.TypeMismatch;
                try self.pushVal(.i32);
            },
            .ref_func => |fi| {
                if (fi >= self.parent.num_funcs) return error.InvalidImmediate;
                try self.pushVal(ValType.funcref);
            },
            .ref_eq => {
                const t1 = try self.popVal();
                const t2 = try self.popVal();
                if (!t1.isRef() or !t2.isRef()) return error.TypeMismatch;
                try self.pushVal(.i32);
            },
            .ref_as_non_null => {
                const t = try self.popVal();
                if (!t.isRef()) return error.TypeMismatch;
                try self.pushVal(t);
            },
            .br_on_null => |l| {
                const t = try self.popVal();
                if (!t.isRef()) return error.TypeMismatch;
                const lt = try self.labelTypes(l);
                try self.popMany(lt);
                try self.pushMany(lt);
                try self.pushVal(t);
            },
            .br_on_non_null => |l| {
                const t = try self.popVal();
                if (!t.isRef()) return error.TypeMismatch;
                const lt = try self.labelTypes(l);
                try self.popMany(lt);
                try self.pushMany(lt);
            },
            // ---- GC（インデックス範囲のみ確認し、スタック型は簡易）----
            .struct_new => |ti| {
                try self.checkTypeIdx(ti);
                try self.pushVal(anyref);
            },
            .struct_new_default => |ti| {
                try self.checkTypeIdx(ti);
                try self.pushVal(anyref);
            },
            .struct_get, .struct_get_s, .struct_get_u => |sf| {
                try self.checkTypeIdx(sf.type_idx);
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .struct_set => |sf| {
                try self.checkTypeIdx(sf.type_idx);
                _ = try self.popVal();
                _ = try self.popVal();
            },
            .array_new => |ti| {
                try self.checkTypeIdx(ti);
                _ = try self.popVal();
                _ = try self.popVal();
                try self.pushVal(anyref);
            },
            .array_new_default => |ti| {
                try self.checkTypeIdx(ti);
                _ = try self.popVal();
                try self.pushVal(anyref);
            },
            .array_new_fixed => |af| {
                try self.checkTypeIdx(af.type_idx);
                var k: usize = 0;
                while (k < af.count) : (k += 1) _ = try self.popVal();
                try self.pushVal(anyref);
            },
            .array_get, .array_get_s, .array_get_u => |ti| {
                try self.checkTypeIdx(ti);
                _ = try self.popVal();
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .array_set => |ti| {
                try self.checkTypeIdx(ti);
                _ = try self.popVal();
                _ = try self.popVal();
                _ = try self.popVal();
            },
            .array_len => {
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .array_fill => |ti| {
                try self.checkTypeIdx(ti);
                _ = try self.popVal();
                _ = try self.popVal();
                _ = try self.popVal();
            },
            .array_copy => |ac| {
                try self.checkTypeIdx(ac.dst_type_idx);
                try self.checkTypeIdx(ac.src_type_idx);
                _ = try self.popVal();
                _ = try self.popVal();
                _ = try self.popVal();
                _ = try self.popVal();
                _ = try self.popVal();
            },
            .ref_test, .ref_test_null, .ref_cast, .ref_cast_null => |ht| {
                try self.checkHeapType(ht);
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .br_on_cast, .br_on_cast_fail => |cb| {
                try self.checkHeapType(cb.src_heap);
                try self.checkHeapType(cb.dst_heap);
                _ = try self.popVal();
                try self.pushVal(anyref);
            },
            .any_convert_extern => {
                _ = try self.popVal();
                try self.pushVal(anyref);
            },
            .extern_convert_any => {
                _ = try self.popVal();
                try self.pushVal(ValType.externref);
            },
            .ref_i31 => {
                try self.popExpect(.i32);
                try self.pushVal(anyref);
            },
            .i31_get_s, .i31_get_u => {
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .table_get => |ti| {
                try self.checkTableIndex(ti);
                try self.popExpect(self.tableIndexType(ti));
                try self.pushVal(ValType.funcref);
            },
            .table_set => |ti| {
                try self.checkTableIndex(ti);
                _ = try self.popVal();
                try self.popExpect(self.tableIndexType(ti));
            },
            .local_get => |li| {
                if (li >= self.local_types.items.len) return error.InvalidImmediate;
                try self.pushVal(self.local_types.items[li]);
            },
            .local_set => |li| {
                if (li >= self.local_types.items.len) return error.InvalidImmediate;
                try self.popExpect(self.local_types.items[li]);
            },
            .local_tee => |li| {
                if (li >= self.local_types.items.len) return error.InvalidImmediate;
                const t = self.local_types.items[li];
                try self.popExpect(t);
                try self.pushVal(t);
            },
            .global_get => |gi| {
                if (gi >= self.parent.num_globals) return error.InvalidImmediate;
                try self.pushVal(self.parent.global_types.items[gi].val_type);
            },
            .global_set => |gi| {
                if (gi >= self.parent.num_globals) return error.InvalidImmediate;
                const gt = self.parent.global_types.items[gi];
                if (!gt.mutable) return error.InvalidImmediate;
                try self.popExpect(gt.val_type);
            },
            .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => |ma| {
                try self.checkMemArg(ma);
                try self.popExpect(self.memIndexType(ma.mem_idx));
                try self.pushVal(switch (insn) {
                    .i32_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u => .i32,
                    .i64_load, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u => .i64,
                    .f32_load => .f32,
                    .f64_load => .f64,
                    else => unreachable,
                });
            },
            .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => |ma| {
                try self.checkMemArg(ma);
                try self.popExpect(switch (insn) {
                    .i32_store, .i32_store8, .i32_store16 => .i32,
                    .i64_store, .i64_store8, .i64_store16, .i64_store32 => .i64,
                    .f32_store => .f32,
                    .f64_store => .f64,
                    else => unreachable,
                });
                try self.popExpect(self.memIndexType(ma.mem_idx));
            },
            .memory_size => |mi| {
                try self.checkMemIdx(mi);
                try self.pushVal(self.memIndexType(mi));
            },
            .memory_grow => |mi| {
                try self.checkMemIdx(mi);
                try self.popExpect(self.memIndexType(mi));
                try self.pushVal(self.memIndexType(mi));
            },
            .memory_fill => |mf| {
                try self.checkMemIdx(mf.mem_idx);
                const at = self.memIndexType(mf.mem_idx);
                try self.popExpect(at);
                try self.popExpect(.i32);
                try self.popExpect(at);
            },
            .memory_copy => |mc| {
                try self.checkMemIdx(mc.dst);
                try self.checkMemIdx(mc.src);
                const dst_t = self.memIndexType(mc.dst);
                const src_t = self.memIndexType(mc.src);
                try self.popExpect(minType(dst_t, src_t));
                try self.popExpect(src_t);
                try self.popExpect(dst_t);
            },
            .memory_init => |mi| {
                try self.checkMemIdx(mi.mem_idx);
                if (mi.data_idx >= self.m.data.len) return error.InvalidImmediate;
                if (self.m.data_count == null) return error.InvalidImmediate;
                const at = self.memIndexType(mi.mem_idx);
                try self.popExpect(.i32);
                try self.popExpect(.i32);
                try self.popExpect(at);
            },
            .data_drop => |di| {
                if (di >= self.m.data.len) return error.InvalidImmediate;
            },
            .table_grow => |ti| {
                try self.checkTableIndex(ti);
                try self.popExpect(.i32);
                _ = try self.popVal();
                try self.pushVal(.i32);
            },
            .table_size => |ti| {
                try self.checkTableIndex(ti);
                try self.pushVal(.i32);
            },
            .table_fill => |ti| {
                try self.checkTableIndex(ti);
                try self.popExpect(.i32);
                _ = try self.popVal();
                try self.popExpect(.i32);
            },
            .table_init => |ti| {
                try self.checkTableIndex(ti.table_idx);
                if (ti.elem_idx >= self.m.elems.len) return error.InvalidImmediate;
                try self.popExpect(.i32);
                try self.popExpect(.i32);
                try self.popExpect(.i32);
            },
            .elem_drop => |ei| {
                if (ei >= self.m.elems.len) return error.InvalidImmediate;
            },
            .table_copy => |tc| {
                try self.checkTableIndex(tc.dst);
                try self.checkTableIndex(tc.src);
                try self.popExpect(.i32);
                try self.popExpect(.i32);
                try self.popExpect(.i32);
            },
            .i32_const => |v| {
                _ = v;
                try self.pushVal(.i32);
            },
            .i64_const => |v| {
                _ = v;
                try self.pushVal(.i64);
            },
            .f32_const => {
                try self.pushVal(.f32);
            },
            .f64_const => {
                try self.pushVal(.f64);
            },
            else => try self.stepNumericOrOther(insn),
        }
    }

    /// 数値演算・比較・変換・SIMD 等の残り。命令ごとに型を決め打ちする。
    fn stepNumericOrOther(self: *FuncValidator, insn: Instruction) Error!void {
        switch (insn) {
            .i32_eqz => {
                try self.popExpect(.i32);
                try self.pushVal(.i32);
            },
            .i64_eqz => {
                try self.popExpect(.i64);
                try self.pushVal(.i32);
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u => {
                try self.popExpect(.i32);
                try self.popExpect(.i32);
                try self.pushVal(.i32);
            },
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                try self.popExpect(.i64);
                try self.popExpect(.i64);
                try self.pushVal(.i32);
            },
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge => {
                try self.popExpect(.f32);
                try self.popExpect(.f32);
                try self.pushVal(.i32);
            },
            .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                try self.popExpect(.f64);
                try self.popExpect(.f64);
                try self.pushVal(.i32);
            },
            .i32_clz, .i32_ctz, .i32_popcnt, .i32_extend8_s, .i32_extend16_s => {
                try self.popExpect(.i32);
                try self.pushVal(.i32);
            },
            .i64_clz, .i64_ctz, .i64_popcnt, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s => {
                try self.popExpect(.i64);
                try self.pushVal(.i64);
            },
            .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr => {
                try self.popExpect(.i32);
                try self.popExpect(.i32);
                try self.pushVal(.i32);
            },
            .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr => {
                try self.popExpect(.i64);
                try self.popExpect(.i64);
                try self.pushVal(.i64);
            },
            .f32_abs, .f32_neg, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f32_sqrt => {
                try self.popExpect(.f32);
                try self.pushVal(.f32);
            },
            .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign => {
                try self.popExpect(.f32);
                try self.popExpect(.f32);
                try self.pushVal(.f32);
            },
            .f64_abs, .f64_neg, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f64_sqrt => {
                try self.popExpect(.f64);
                try self.pushVal(.f64);
            },
            .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign => {
                try self.popExpect(.f64);
                try self.popExpect(.f64);
                try self.pushVal(.f64);
            },
            // conversions
            .i32_wrap_i64 => {
                try self.popExpect(.i64);
                try self.pushVal(.i32);
            },
            .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_sat_f32_s, .i32_trunc_sat_f32_u, .i32_reinterpret_f32 => {
                try self.popExpect(.f32);
                try self.pushVal(.i32);
            },
            .i32_trunc_f64_s, .i32_trunc_f64_u, .i32_trunc_sat_f64_s, .i32_trunc_sat_f64_u => {
                try self.popExpect(.f64);
                try self.pushVal(.i32);
            },
            .i64_extend_i32_s, .i64_extend_i32_u => {
                try self.popExpect(.i32);
                try self.pushVal(.i64);
            },
            .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_sat_f32_s, .i64_trunc_sat_f32_u => {
                try self.popExpect(.f32);
                try self.pushVal(.i64);
            },
            .i64_trunc_f64_s, .i64_trunc_f64_u, .i64_trunc_sat_f64_s, .i64_trunc_sat_f64_u, .i64_reinterpret_f64 => {
                try self.popExpect(.f64);
                try self.pushVal(.i64);
            },
            .f32_convert_i32_s, .f32_convert_i32_u, .f32_reinterpret_i32 => {
                try self.popExpect(.i32);
                try self.pushVal(.f32);
            },
            .f32_convert_i64_s, .f32_convert_i64_u => {
                try self.popExpect(.i64);
                try self.pushVal(.f32);
            },
            .f32_demote_f64 => {
                try self.popExpect(.f64);
                try self.pushVal(.f32);
            },
            .f64_convert_i32_s, .f64_convert_i32_u => {
                try self.popExpect(.i32);
                try self.pushVal(.f64);
            },
            .f64_convert_i64_s, .f64_convert_i64_u => {
                try self.popExpect(.i64);
                try self.pushVal(.f64);
            },
            .f64_promote_f32 => {
                try self.popExpect(.f32);
                try self.pushVal(.f64);
            },
            .simd => |si| try self.stepSimd(si),
            else => return error.TypeMismatch,
        }
    }

    fn stepSimd(self: *FuncValidator, si: instr.SimdInstr) Error!void {
        const def = instr.simdDef(si.op) orelse return error.InvalidImmediate;
        switch (def.imm) {
            .const16 => {
                try self.pushVal(.v128);
                return;
            },
            .shuffle => {
                try self.popExpect(.v128);
                try self.popExpect(.v128);
                try self.pushVal(.v128);
                return;
            },
            .lane => {
                // レーン操作の型はファミリ/形状から決まるが、
                // ここでは v128 を基本形として扱い、extract/replace 系のみ調整。
                // 安全側: まず v128 が 1 個あるか確認して結果 v128 を積む。
                // 具体的には def.family や shape に依存するため簡易化。
                _ = try self.popVal();
                try self.pushVal(.v128);
                return;
            },
            .memarg, .memarg_lane => {
                try self.popExpect(.i32);
                // load は v128 を返す、store は v128 を消費する。
                if (def.shape == .store) {
                    try self.popExpect(.v128);
                } else {
                    try self.pushVal(.v128);
                }
                return;
            },
            .none => {},
        }
        // 残りは形状別。大体の SIMD は v128 入力 → v128 出力だが、
        // レーンアクセスなどは lane 側の型になる。実用上はデコード済みの
        // 命令列が正しい wasm から来ることを前提に、必要数の v128 を消費して
        // v128 を返す簡易検証にする（型厳密性は将来強化）。
        try self.popExpect(.v128);
        try self.pushVal(.v128);
    }

    fn markUnreachable(self: *FuncValidator) void {
        const frame = self.current();
        self.stack.items.len = frame.base;
        frame.unreachable_ = true;
    }

    fn checkTypeIdx(self: *FuncValidator, ti: u32) Error!void {
        if (ti >= self.types.len) return error.InvalidImmediate;
    }

    fn checkHeapType(self: *FuncValidator, ht: value.HeapType) Error!void {
        if (ht == .type_idx) try self.checkTypeIdx(ht.type_idx);
    }

    fn checkTableIndex(self: *FuncValidator, ti: u32) Error!void {
        if (ti >= self.parent.num_tables) return error.InvalidImmediate;
    }

    fn checkMemIdx(self: *FuncValidator, mi: u32) Error!void {
        if (mi >= self.parent.num_memories) return error.InvalidImmediate;
    }

    fn checkMemArg(self: *FuncValidator, ma: instr.MemArg) Error!void {
        try self.checkMemIdx(ma.mem_idx);
    }

    fn memIndexType(self: *FuncValidator, mi: u32) ValType {
        if (mi < self.m.mems.len) return if (self.m.mems[mi].limits.addr_type == .i64) .i64 else .i32;
        return .i32;
    }

    fn tableIndexType(self: *FuncValidator, ti: u32) ValType {
        // テーブルは現状 i32 インデックス（table64 対応はテーブル定義から引く）。
        _ = self;
        _ = ti;
        return .i32;
    }

    fn tagParams(self: *FuncValidator, ti: u32) ?[]const ValType {
        if (ti >= self.parent.tag_params.items.len) return null;
        return self.parent.tag_params.items[ti];
    }
};

const anyref: ValType = .{ .ref = .{ .nullable = true, .heap_type = .any } };

fn isNumeric(t: ValType) bool {
    return switch (t) {
        .i32, .i64, .f32, .f64, .v128 => true,
        .ref => false,
    };
}

fn minType(a: ValType, b: ValType) ValType {
    if (a.eql(b)) return a;
    return .i32;
}

// ---- テスト ----

const testing = std.testing;
const decoder = @import("decoder.zig");

fn validateBytes(alloc: std.mem.Allocator, bytes: []const u8) Error!void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var d = decoder.Decoder.init(arena.allocator(), bytes);
    const m = d.decode() catch return error.InvalidCode;
    var val = Validator{ .alloc = alloc, .m = &m };
    defer val.deinit();
    try val.validateModule();
}

test "validator rejects i32.add with i64 operand" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x42, 0x01, 0x42, 0x02, 0x6A, 0x0B };
    try testing.expectError(error.TypeMismatch, validateBytes(testing.allocator, &bytes));
}

test "validator rejects result type mismatch at function end" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x42, 0x01, 0x0B };
    try testing.expectError(error.TypeMismatch, validateBytes(testing.allocator, &bytes));
    const ok = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x01, 0x41, 0x02, 0x6A, 0x0B };
    try validateBytes(testing.allocator, &ok);
}

test "validator rejects out-of-range indexes" {
    // call to undefined function index 5
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x10, 0x05, 0x0B, // call 5
    };
    try testing.expectError(error.InvalidImmediate, validateBytes(testing.allocator, &bytes));

    // export of undefined function index
    const bytes2 = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x03, // export "f" func 3 (only 0 exists)
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B,
    };
    try testing.expectError(error.InvalidIndex, validateBytes(testing.allocator, &bytes2));
}

test "validator rejects bad branch depth" {
    // br 1 at top level (only func label exists)
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x0C, 0x01, 0x0B, // br 1
    };
    try testing.expectError(error.InvalidControl, validateBytes(testing.allocator, &bytes));
}

test "validator rejects local/global/memory index out of range" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x20, 0x01, 0x0B };
    try testing.expectError(error.InvalidImmediate, validateBytes(testing.allocator, &bytes));
    const bytes2 = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x07, 0x01, 0x05, 0x00, 0x23, 0x00, 0x1A, 0x0B };
    try testing.expectError(error.InvalidImmediate, validateBytes(testing.allocator, &bytes2));
}

test "validator accepts a well-typed function" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x01, 0x41, 0x02, 0x6A, 0x0B };
    try validateBytes(testing.allocator, &bytes);
}

test "validator does not panic on malformed modules" {
    // 先頭を切り詰めた wasm、壊れたセクション長、ランダムなバイト列。
    const good = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00,
        0x41, 0x01, 0x41, 0x02, 0x6A, 0x0B,
    };
    var i: usize = 0;
    while (i < good.len) : (i += 1) {
        // 検証 or デコードがエラーを返すか成功するかのどちらでもよいが、panic してはならない。
        _ = validateBytes(testing.allocator, good[0..i]) catch {};
    }
    // 壊れたバイト列
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    var k: usize = 0;
    while (k < 200) : (k += 1) {
        var buf: [64]u8 = undefined;
        rnd.bytes(&buf);
        _ = validateBytes(testing.allocator, &buf) catch {};
    }
}

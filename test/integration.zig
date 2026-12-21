//! 実際の Zig ソースを wasm32-wasi へコンパイルした成果物をエンジンで
//! 実行する統合テスト。wasm のパスは build.zig が生成する build_options
//! から受け取る。成果物（.wasm）はリポジトリに含めず、ビルドのたびに生成する。
const std = @import("std");
const engine = @import("wasmium").engine;
const build_options = @import("build_options");

fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    return std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .unlimited);
}

test "compiled zig hello world runs" {
    const alloc = std.testing.allocator;
    const wasm = try readFileAlloc(alloc, build_options.hw_wasm_path);
    defer alloc.free(wasm);

    var e = try engine.Engine.init(alloc, &.{}, &.{});
    defer e.deinit();

    const idx = try e.load(wasm);
    try e.run(idx);

    try std.testing.expectEqual(@as(u32, 0), e.exitCode().?);
    try std.testing.expectEqualStrings("hello world\n", e.stdout());
    try std.testing.expectEqualStrings("", e.stderr());
}

test "snapshot and resume preserve runtime state" {
    const alloc = std.testing.allocator;
    const wasm = try readFileAlloc(alloc, build_options.state_wasm_path);
    defer alloc.free(wasm);

    var e = try engine.Engine.init(alloc, &.{"prog"}, &.{"KEY=VAL"});
    defer e.deinit();

    const idx = try e.load(wasm);
    try e.run(idx);

    // run 後: counter=1、stdout="tick\n"。
    try std.testing.expectEqualStrings("tick\n", e.stdout());
    try std.testing.expectEqual(@as(?u32, 0), e.exitCode());

    const snap = try e.snapshot(alloc);
    defer alloc.free(snap);

    var e2 = try engine.Engine.resumeFrom(alloc, snap);
    defer e2.deinit();

    // stdout と exit_code が保持されている。
    try std.testing.expectEqualStrings("tick\n", e2.stdout());
    try std.testing.expectEqual(@as(?u32, 0), e2.exitCode());

    // グローバル counter が保持されている（1 -> 2）。
    const result = try e2.invoke(idx, "bump", &.{});
    defer e2.alloc.free(result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqual(@as(i32, 2), result[0].i32);

    // stdout バッファも引き継がれ、追記される。
    const r2 = try e2.invoke(idx, "tick", &.{});
    defer e2.alloc.free(r2);
    try std.testing.expectEqualStrings("tick\ntick\n", e2.stdout());
}

const interp = @import("wasmium").interp;
const value = @import("wasmium").value;

/// testdata/hostcall.zig がインポートする `zatta.answer(i32) -> i32`。
/// 引数にホスト側の値 `bias` を足して返す。
fn hostAnswer(ctx: interp.HostCtx, args: []const value.Value, results: []value.Value) interp.Error!void {
    const bias: i32 = @as(*i32, @ptrCast(@alignCast(ctx.userdata.?))).*;
    results[0] = .{ .i32 = args[0].i32 + bias };
}

test "compiled zig module calls a custom host module" {
    const alloc = std.testing.allocator;
    const wasm = try readFileAlloc(alloc, build_options.hostcall_wasm_path);
    defer alloc.free(wasm);

    var bias: i32 = 1000;
    var e = try engine.Engine.init(alloc, &.{}, &.{});
    defer e.deinit();
    // 未登録のままではロードできない（ケーパビリティとして強制される）。
    try std.testing.expectError(error.UnknownImportModule, e.load(wasm));

    try e.registerHostModule("zatta", &.{
        .{
            .name = "answer",
            .type = .{ .params = &.{.i32}, .results = &.{.i32} },
            .userdata = &bias,
            .func = hostAnswer,
        },
    });
    const idx = try e.load(wasm);
    try e.run(idx);
    // main は _start から hostcall.answer(42) を呼び、結果 (1042) を出力する。
    try std.testing.expectEqualStrings("1042\n", e.stdout());

    // エクスポート `ask` 経由でも同じホスト関数を呼べる。
    const r = try e.invoke(idx, "ask", &.{.{ .i32 = 7 }});
    defer e.alloc.free(r);
    try std.testing.expectEqual(@as(i32, 1007), r[0].i32);

    // snapshot → resume 後、同じ順序で再登録すればホスト関数が呼べる。
    bias = 20;
    const saved = try e.snapshot(alloc);
    defer alloc.free(saved);
    var e2 = try engine.Engine.resumeFrom(alloc, saved);
    defer e2.deinit();
    var bias2: i32 = 4;
    try e2.registerHostModule("zatta", &.{
        .{
            .name = "answer",
            .type = .{ .params = &.{.i32}, .results = &.{.i32} },
            .userdata = &bias2,
            .func = hostAnswer,
        },
    });
    const r2 = try e2.invoke(idx, "ask", &.{.{ .i32 = 7 }});
    defer e2.alloc.free(r2);
    try std.testing.expectEqual(@as(i32, 11), r2[0].i32);
}

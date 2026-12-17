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

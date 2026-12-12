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

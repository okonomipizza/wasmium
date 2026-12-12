//! wasmium CLI — 引数で与えた wasm ファイルを読み込み、WASI インポートを
//! 解決して実行する。標準出力・標準エラーはプログラム終了後にまとめて実
//! stdout / stderr へ書き出す（WasiCtx がバッファリングするため）。
//!
//! 使い方: wasmium <file.wasm> [args...]
//! 終了コードは proc_exit の値（無ければ 0）。

const std = @import("std");
const Io = std.Io;

const wasmium = @import("wasmium");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        try writeStderr(io, "Usage: wasmium <file.wasm> [args...]\n");
        std.process.exit(2);
    }

    const wasm_path = args[1];
    // WASI の argv は argv[0] = プログラム名（= wasm パス）。
    const wasi_args: []const []const u8 = args[1..];

    const wasm = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, wasm_path, gpa, .unlimited) catch |err| {
        try writeStderrFmt(io, "error: cannot read '{s}': {s}\n", .{ wasm_path, @errorName(err) });
        std.process.exit(1);
    };
    defer gpa.free(wasm);

    const environ = try buildEnviron(arena, init.environ_map);

    var engine = try wasmium.engine.Engine.init(gpa, wasi_args, environ);
    defer engine.deinit();

    const module_idx = engine.load(wasm) catch |err| {
        try writeStderrFmt(io, "error: cannot load '{s}': {s}\n", .{ wasm_path, @errorName(err) });
        std.process.exit(1);
    };
    engine.run(module_idx) catch |err| {
        try writeStderrFmt(io, "error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    // プログラム終了後に、溜まった出力を実 stdout / stderr へ流す。
    try writeStdout(io, engine.stdout());
    try writeStderr(io, engine.stderr());

    const code: u8 = @truncate(engine.exitCode() orelse 0);
    std.process.exit(code);
}

/// 環境変数 Map を WASI の `KEY=VAL` スライスへ変換する（arena から確保）。
fn buildEnviron(arena: std.mem.Allocator, map: *const std.process.Environ.Map) ![]const []const u8 {
    const keys = map.keys();
    const vals = map.values();
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    for (keys, vals) |k, v| {
        const s = try std.fmt.allocPrint(arena, "{s}={s}", .{ k, v });
        try list.append(arena, s);
    }
    return list.items;
}

fn writeStdout(io: Io, bytes: []const u8) !void {
    try writeFile(io, Io.File.stdout(), bytes);
}

fn writeStderr(io: Io, bytes: []const u8) !void {
    try writeFile(io, Io.File.stderr(), bytes);
}

fn writeStderrFmt(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(Io.File.stderr(), io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

fn writeFile(io: Io, file: Io.File, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .init(file, io, &buf);
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

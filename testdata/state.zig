//! snapshot / resume の統合テスト用。可変グローバル（counter）と stdout
//! 出力を持ち、resume 後に実行時状態が保持されていることを確認する。
//! wasm32-wasi ターゲットにコンパイルされ、成果物（.wasm）はビルドの
//! たびに生成する（リポジトリには含めない）。
const std = @import("std");

var counter: i32 = 0;

/// counter を +1 して現在値を返す。resume 前後で値が継続することを検証する。
fn bump() callconv(.c) i32 {
    counter += 1;
    return counter;
}
comptime {
    @export(&bump, .{ .name = "bump" });
}

/// "tick\n" を stdout へ書く。resume 後にバッファが引き継がれることを検証する。
fn tick() callconv(.c) void {
    const msg = "tick\n";
    const iov = [_]std.os.wasi.ciovec_t{.{
        .base = msg.ptr,
        .len = msg.len,
    }};
    var nwritten: usize = 0;
    _ = std.os.wasi.fd_write(1, &iov, 1, &nwritten);
}
comptime {
    @export(&tick, .{ .name = "tick" });
}

pub fn main() void {
    counter = 1; // 直接代入（bump を呼ぶと inlining で状態確認が曖昧になるため）
    tick(); // stdout = "tick\n"
}

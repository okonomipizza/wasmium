//! wasm32-wasi ターゲットにコンパイルしてエンジンの動作確認に使う
//! テスト用プログラム。ビルド時に毎回 wasm へコンパイルされ、成果物
//! （.wasm）はリポジトリに含めない（.gitignore で除外）。
const std = @import("std");

pub fn main() void {
    const msg = "hello world\n";
    const iov = [_]std.os.wasi.ciovec_t{.{
        .base = msg.ptr,
        .len = msg.len,
    }};
    var nwritten: usize = 0;
    _ = std.os.wasi.fd_write(1, &iov, 1, &nwritten);
}

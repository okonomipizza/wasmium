//! カスタムホストモジュール (`zatta.answer`) の統合テスト用。
//! wasm32-wasi ターゲットにコンパイルされ、成果物（.wasm）はビルドのたびに
//! 生成する（リポジトリには含めない）。
const std = @import("std");

extern "zatta" fn answer(x: i32) i32;

/// ホスト関数 answer(x) を呼んでその戻り値を返す。snapshot / resume 後の
/// 再バインドの検証にも使う。
fn ask(x: i32) callconv(.c) i32 {
    return answer(x);
}
comptime {
    @export(&ask, .{ .name = "ask" });
}

fn putU32(v: u32) void {
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    var x = v;
    if (x == 0) {
        buf[0] = '0';
        n = 1;
    } else {
        var tmp: [16]u8 = undefined;
        var k: usize = 0;
        while (x > 0) : (x /= 10) {
            tmp[k] = @intCast('0' + x % 10);
            k += 1;
        }
        while (k > 0) {
            k -= 1;
            buf[n] = tmp[k];
            n += 1;
        }
    }
    const iov = [_]std.os.wasi.ciovec_t{.{
        .base = &buf,
        .len = n,
    }};
    var nwritten: usize = 0;
    _ = std.os.wasi.fd_write(1, &iov, 1, &nwritten);
}

pub fn main() void {
    // ask(42) の結果を 10 進で出力する（末尾改行なし）。
    const v = ask(42);
    putU32(if (v < 0) 0 else @intCast(v));
    const nl = "\n";
    const iov = [_]std.os.wasi.ciovec_t{.{
        .base = nl.ptr,
        .len = 1,
    }};
    var nwritten: usize = 0;
    _ = std.os.wasi.fd_write(1, &iov, 1, &nwritten);
}

const std = @import("std");
const reader = @import("reader.zig");
const value = @import("value.zig");

const Reader = reader.Reader;
const ValType = value.ValType;
const HeapType = value.HeapType;
const readValType = value.readValType;

pub const Error = error{
    UnsupportedOpcode,
    UnsupportedBlockType,
    UnterminatedBlock,
    UnexpectedElse,
    ExtraEnd,
    InvalidValueType,
} || reader.Error || std.mem.Allocator.Error;

/// block / loop / if のブロック型。MVP では空（0x40）か単一の値型、
/// 多値ブロックでは type index（s33）。
pub const BlockType = union(enum) {
    empty,
    value: ValType,
    /// type index 形式のブロック型（多値。params と results を FuncType で持つ）。
    type_idx: u32,
};

/// メモリ load/store の即値（アラインメント + オフセット）。
/// `offset` は u64。memory32 の LEB 値と memory64 の LEB 値は同じ
/// バイト列で符号化されるため、常に u64 で読む（値が u32 に収まらない
/// ケースは memory64 専用）。
pub const MemArg = struct {
    alignment: u32,
    offset: u64,
    /// multi-memory: 対象メモリ番号。memidx フラグが無い場合は暗黙に 0。
    mem_idx: u32 = 0,
};

/// br_table のラベル列 + デフォルトラベル。
pub const BrTable = struct {
    labels: []const u32,
    default: u32,
};

/// block 命令。`end` は対応する end 命令のリスト上のインデックス。
pub const Block = struct {
    block_type: BlockType,
    end: u32,
};

/// loop 命令。`end` は対応する end 命令のリスト上のインデックス。
pub const Loop = struct {
    block_type: BlockType,
    end: u32,
};

/// if 命令。`else_` は else 命令のインデックス（無ければ null）。
pub const If = struct {
    block_type: BlockType,
    else_: ?u32,
    end: u32,
};

/// try_table の catch 節の種類。
pub const CatchKind = enum { catch_, catch_ref, catch_all, catch_all_ref };

/// try_table の catch 節。`tag` はタグインデックス（catch_all 系では未使用）。
/// `label` は try_table の外側のラベルを指す depth。
pub const Catch = struct {
    kind: CatchKind,
    tag: u32 = 0,
    label: u32,
};

/// try_table 命令。`end` は対応する end 命令のリスト上のインデックス。
pub const TryTable = struct {
    block_type: BlockType,
    catches: []const Catch,
    end: u32,
};

pub const CallIndirect = struct {
    type_idx: u32,
    table_idx: u32,
};

/// memory.init の即値（dataidx + memidx）。
pub const MemoryInit = struct {
    data_idx: u32,
    mem_idx: u32,
};

/// table.init の即値（elemidx + tableidx）。
pub const TableInit = struct {
    elem_idx: u32,
    table_idx: u32,
};

/// table.copy の即値（dst tableidx + src tableidx）。
pub const TableCopy = struct {
    dst: u32,
    src: u32,
};

/// memory.fill の即値（memidx）。
pub const MemoryFill = struct {
    mem_idx: u32,
};

/// memory.copy の即値（dst memidx + src memidx）。
pub const MemoryCopy = struct {
    dst: u32,
    src: u32,
};

/// br_on_cast / br_on_cast_fail の即値。
/// castop のビット 0 が src の nullable、ビット 1 が dst の nullable。
pub const CastBranch = struct {
    label: u32,
    src_nullable: bool,
    dst_nullable: bool,
    src_heap: HeapType,
    dst_heap: HeapType,
};

/// struct.get / get_s / get_u / set の即値。
pub const StructField = struct {
    type_idx: u32,
    field_idx: u32,
};

/// array.new_fixed の即値。
pub const ArrayNewFixed = struct {
    type_idx: u32,
    count: u32,
};

/// array.copy の即値。
pub const ArrayCopy = struct {
    dst_type_idx: u32,
    src_type_idx: u32,
};

// ---- SIMD（表駆動）----

/// SIMD 命令の即値レイアウト。decode はこれに従い即値を読む。
pub const SimdImm = enum { none, lane, shuffle, memarg, memarg_lane, const16 };

/// SIMD レーン型。レーン演算の対象型とレーン数を表す。
pub const SimdLane = enum { i8x16, i16x8, i32x4, i64x2, f32x4, f64x2 };

/// SIMD 実行形状。実行 dispatch の分岐軸。
pub const SimdShape = enum {
    const16,
    splat,
    extract,
    replace,
    shuffle,
    swizzle,
    unary,
    binary,
    ternary,
    cmp,
    reduce,
    load,
    store,
};

/// extract レーンの符号拡張（signed / unsigned）。extract 以外は none。
/// 比較・min/max・飽和加減算でも signed / unsigned を表す。
pub const SimdSign = enum { signed, unsigned, none };

/// SIMD 演算族。unary/binary/ternary/cmp/reduce の具体的な演算。
pub const SimdFamily = enum {
    none,
    // 整数 wrapping 算術（add/sub/mul）と浮動小数算術（add/sub/mul/div）。
    add,
    sub,
    mul,
    div,
    // 単項：neg（符号ビット反転／wrapping 負値）、abs（符号ビットクリア／wrapping 絶対値）、popcnt。
    neg,
    abs,
    popcnt,
    // 最小・最大（整数は signed/unsigned、浮動小数は NaN 伝播 or pseudo）。
    min,
    max,
    pmin,
    pmax,
    // 浮動小数丸め（単項）。
    sqrt,
    ceil,
    floor,
    trunc,
    nearest,
    // 比較。
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    // 飽和加減算。
    add_sat,
    sub_sat,
    // シフト（シフト量はスタックの i32）。
    shl,
    shr_s,
    shr_u,
    // 特殊整数演算。
    avgr_u,
    q15mulr_sat_s,
    dot_i16x8_s,
    // relaxed SIMD（決定的プロファイル）。
    // dot_i7x16_s / dot_i7x16_add_s: i8×i8（両符号付き）のペア和を i16 に wrapping。
    // relaxed_madd / relaxed_nmadd: 決定的プロファイルでは unfused（a*b+c、二重丸め）。
    dot_i7x16_s,
    dot_i7x16_add_s,
    relaxed_madd,
    relaxed_nmadd,
    // 拡張（widening）演算。ソースは result lane の半分幅・倍レーン。
    extadd_pairwise_s,
    extadd_pairwise_u,
    extmul_low_s,
    extmul_high_s,
    extmul_low_u,
    extmul_high_u,
    // 拡張（extend）：narrower → wider の符号/ゼロ拡張（low/high 半分）。lane は result（wider）。
    extend_low_s,
    extend_high_s,
    extend_low_u,
    extend_high_u,
    // 縮小（narrow）：wider → narrower の飽和。lane は result（narrower）。
    narrow_s,
    narrow_u,
    // float↔int 変換（trunc_sat は float → i32x4、convert は i32x4 → float）。
    // trunc_sat の lane はソース float、convert の lane は result float。
    trunc_sat_s,
    trunc_sat_u,
    convert_s,
    convert_u,
    // float の幅変換（demote は f64x2→f32x4、promote は f32x4→f64x2）。lane は result。
    demote_zero,
    promote_low,
    // ビット演算。
    bitand,
    bitor,
    bitxor,
    bitandnot,
    bitnot,
    bitselect,
    // リダクション。
    any_true,
    all_true,
    bitmask,
};

/// SIMD 命令 1 個分のメタデータ。decode と実行が同じ表を共有する。
pub const SimdDef = struct {
    op: u32,
    imm: SimdImm,
    shape: SimdShape,
    lane: SimdLane,
    family: SimdFamily = .none,
    sign: SimdSign = .none,
};

/// SIMD 命令の即値ペイロード。def.imm に応じた変種を保持する。
pub const SimdImmPayload = union(SimdImm) {
    none: void,
    lane: u8,
    shuffle: [16]u8,
    memarg: MemArg,
    memarg_lane: struct { memarg: MemArg, lane: u8 },
    const16: [16]u8,
};

/// デコード済みの SIMD 命令。op は 0xFD のサブオペコード。
pub const SimdInstr = struct {
    op: u32,
    imm: SimdImmPayload,
};

/// SIMD 命令インベントリ。これが命令表の真実源。op 昇順でなくてもよいが、
/// 現状は op 昇順に近い並びで、load/store・レーンアクセス・純演算を網羅。
pub const simd_table = [_]SimdDef{
    // ---- load/store（memarg）----
    .{ .op = 0x00, .imm = .memarg, .shape = .load, .lane = .i8x16 }, // v128.load
    .{ .op = 0x01, .imm = .memarg, .shape = .load, .lane = .i16x8 }, // v128.load8x8_s
    .{ .op = 0x02, .imm = .memarg, .shape = .load, .lane = .i16x8 }, // v128.load8x8_u
    .{ .op = 0x03, .imm = .memarg, .shape = .load, .lane = .i32x4 }, // v128.load16x4_s
    .{ .op = 0x04, .imm = .memarg, .shape = .load, .lane = .i32x4 }, // v128.load16x4_u
    .{ .op = 0x05, .imm = .memarg, .shape = .load, .lane = .i64x2 }, // v128.load32x2_s
    .{ .op = 0x06, .imm = .memarg, .shape = .load, .lane = .i64x2 }, // v128.load32x2_u
    .{ .op = 0x07, .imm = .memarg, .shape = .load, .lane = .i8x16 }, // v128.load8_splat
    .{ .op = 0x08, .imm = .memarg, .shape = .load, .lane = .i16x8 }, // v128.load16_splat
    .{ .op = 0x09, .imm = .memarg, .shape = .load, .lane = .i32x4 }, // v128.load32_splat
    .{ .op = 0x0A, .imm = .memarg, .shape = .load, .lane = .i64x2 }, // v128.load64_splat
    .{ .op = 0x0B, .imm = .memarg, .shape = .store, .lane = .i8x16 }, // v128.store
    .{ .op = 0x0C, .imm = .const16, .shape = .const16, .lane = .i8x16 }, // v128.const
    .{ .op = 0x0D, .imm = .shuffle, .shape = .shuffle, .lane = .i8x16 }, // i8x16.shuffle
    .{ .op = 0x0E, .imm = .none, .shape = .swizzle, .lane = .i8x16 }, // i8x16.swizzle
    .{ .op = 0x0F, .imm = .none, .shape = .splat, .lane = .i8x16 }, // i8x16.splat
    .{ .op = 0x10, .imm = .none, .shape = .splat, .lane = .i16x8 }, // i16x8.splat
    .{ .op = 0x11, .imm = .none, .shape = .splat, .lane = .i32x4 }, // i32x4.splat
    .{ .op = 0x12, .imm = .none, .shape = .splat, .lane = .i64x2 }, // i64x2.splat
    .{ .op = 0x13, .imm = .none, .shape = .splat, .lane = .f32x4 }, // f32x4.splat
    .{ .op = 0x14, .imm = .none, .shape = .splat, .lane = .f64x2 }, // f64x2.splat
    .{ .op = 0x15, .imm = .lane, .shape = .extract, .lane = .i8x16, .sign = .signed }, // i8x16.extract_lane_s
    .{ .op = 0x16, .imm = .lane, .shape = .extract, .lane = .i8x16, .sign = .unsigned }, // i8x16.extract_lane_u
    .{ .op = 0x17, .imm = .lane, .shape = .replace, .lane = .i8x16 }, // i8x16.replace_lane
    .{ .op = 0x18, .imm = .lane, .shape = .extract, .lane = .i16x8, .sign = .signed }, // i16x8.extract_lane_s
    .{ .op = 0x19, .imm = .lane, .shape = .extract, .lane = .i16x8, .sign = .unsigned }, // i16x8.extract_lane_u
    .{ .op = 0x1A, .imm = .lane, .shape = .replace, .lane = .i16x8 }, // i16x8.replace_lane
    .{ .op = 0x1B, .imm = .lane, .shape = .extract, .lane = .i32x4 }, // i32x4.extract_lane
    .{ .op = 0x1C, .imm = .lane, .shape = .replace, .lane = .i32x4 }, // i32x4.replace_lane
    .{ .op = 0x1D, .imm = .lane, .shape = .extract, .lane = .i64x2 }, // i64x2.extract_lane
    .{ .op = 0x1E, .imm = .lane, .shape = .replace, .lane = .i64x2 }, // i64x2.replace_lane
    .{ .op = 0x1F, .imm = .lane, .shape = .extract, .lane = .f32x4 }, // f32x4.extract_lane
    .{ .op = 0x20, .imm = .lane, .shape = .replace, .lane = .f32x4 }, // f32x4.replace_lane
    .{ .op = 0x21, .imm = .lane, .shape = .extract, .lane = .f64x2 }, // f64x2.extract_lane
    .{ .op = 0x22, .imm = .lane, .shape = .replace, .lane = .f64x2 }, // f64x2.replace_lane

    // ---- 比較（cmp）----
    .{ .op = 0x23, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .eq },
    .{ .op = 0x24, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .ne },
    .{ .op = 0x25, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .lt, .sign = .signed },
    .{ .op = 0x26, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .lt, .sign = .unsigned },
    .{ .op = 0x27, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .gt, .sign = .signed },
    .{ .op = 0x28, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .gt, .sign = .unsigned },
    .{ .op = 0x29, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .le, .sign = .signed },
    .{ .op = 0x2A, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .le, .sign = .unsigned },
    .{ .op = 0x2B, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .ge, .sign = .signed },
    .{ .op = 0x2C, .imm = .none, .shape = .cmp, .lane = .i8x16, .family = .ge, .sign = .unsigned },
    .{ .op = 0x2D, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .eq },
    .{ .op = 0x2E, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .ne },
    .{ .op = 0x2F, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .lt, .sign = .signed },
    .{ .op = 0x30, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .lt, .sign = .unsigned },
    .{ .op = 0x31, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .gt, .sign = .signed },
    .{ .op = 0x32, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .gt, .sign = .unsigned },
    .{ .op = 0x33, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .le, .sign = .signed },
    .{ .op = 0x34, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .le, .sign = .unsigned },
    .{ .op = 0x35, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .ge, .sign = .signed },
    .{ .op = 0x36, .imm = .none, .shape = .cmp, .lane = .i16x8, .family = .ge, .sign = .unsigned },
    .{ .op = 0x37, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .eq },
    .{ .op = 0x38, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .ne },
    .{ .op = 0x39, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .lt, .sign = .signed },
    .{ .op = 0x3A, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .lt, .sign = .unsigned },
    .{ .op = 0x3B, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .gt, .sign = .signed },
    .{ .op = 0x3C, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .gt, .sign = .unsigned },
    .{ .op = 0x3D, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .le, .sign = .signed },
    .{ .op = 0x3E, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .le, .sign = .unsigned },
    .{ .op = 0x3F, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .ge, .sign = .signed },
    .{ .op = 0x40, .imm = .none, .shape = .cmp, .lane = .i32x4, .family = .ge, .sign = .unsigned },
    .{ .op = 0x41, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .eq },
    .{ .op = 0x42, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .ne },
    .{ .op = 0x43, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .lt },
    .{ .op = 0x44, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .gt },
    .{ .op = 0x45, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .le },
    .{ .op = 0x46, .imm = .none, .shape = .cmp, .lane = .f32x4, .family = .ge },
    .{ .op = 0x47, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .eq },
    .{ .op = 0x48, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .ne },
    .{ .op = 0x49, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .lt },
    .{ .op = 0x4A, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .gt },
    .{ .op = 0x4B, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .le },
    .{ .op = 0x4C, .imm = .none, .shape = .cmp, .lane = .f64x2, .family = .ge },

    // ---- ビット演算 ----
    .{ .op = 0x4D, .imm = .none, .shape = .unary, .lane = .i8x16, .family = .bitnot },
    .{ .op = 0x4E, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .bitand },
    .{ .op = 0x4F, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .bitandnot },
    .{ .op = 0x50, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .bitor },
    .{ .op = 0x51, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .bitxor },
    .{ .op = 0x52, .imm = .none, .shape = .ternary, .lane = .i8x16, .family = .bitselect },
    .{ .op = 0x53, .imm = .none, .shape = .reduce, .lane = .i8x16, .family = .any_true },

    // ---- load/store lane（memarg + lane）と load_zero ----------------
    .{ .op = 0x54, .imm = .memarg_lane, .shape = .load, .lane = .i8x16 }, // v128.load8_lane
    .{ .op = 0x55, .imm = .memarg_lane, .shape = .load, .lane = .i16x8 }, // v128.load16_lane
    .{ .op = 0x56, .imm = .memarg_lane, .shape = .load, .lane = .i32x4 }, // v128.load32_lane
    .{ .op = 0x57, .imm = .memarg_lane, .shape = .load, .lane = .i64x2 }, // v128.load64_lane
    .{ .op = 0x58, .imm = .memarg_lane, .shape = .store, .lane = .i8x16 }, // v128.store8_lane
    .{ .op = 0x59, .imm = .memarg_lane, .shape = .store, .lane = .i16x8 }, // v128.store16_lane
    .{ .op = 0x5A, .imm = .memarg_lane, .shape = .store, .lane = .i32x4 }, // v128.store32_lane
    .{ .op = 0x5B, .imm = .memarg_lane, .shape = .store, .lane = .i64x2 }, // v128.store64_lane
    .{ .op = 0x5C, .imm = .memarg, .shape = .load, .lane = .i64x2 }, // v128.load32_zero
    .{ .op = 0x5D, .imm = .memarg, .shape = .load, .lane = .i64x2 }, // v128.load64_zero
    .{ .op = 0x5E, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .demote_zero }, // f32x4.demote_f64x2_zero
    .{ .op = 0x5F, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .promote_low }, // f64x2.promote_low_f32x4

    // ---- i8x16 ----
    .{ .op = 0x60, .imm = .none, .shape = .unary, .lane = .i8x16, .family = .abs },
    .{ .op = 0x61, .imm = .none, .shape = .unary, .lane = .i8x16, .family = .neg },
    .{ .op = 0x62, .imm = .none, .shape = .unary, .lane = .i8x16, .family = .popcnt },
    .{ .op = 0x63, .imm = .none, .shape = .reduce, .lane = .i8x16, .family = .all_true },
    .{ .op = 0x64, .imm = .none, .shape = .reduce, .lane = .i8x16, .family = .bitmask },
    .{ .op = 0x65, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .narrow_s }, // i8x16.narrow_i16x8_s
    .{ .op = 0x66, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .narrow_u }, // i8x16.narrow_i16x8_u
    .{ .op = 0x6B, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .shl },
    .{ .op = 0x6C, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .shr_s },
    .{ .op = 0x6D, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .shr_u },
    .{ .op = 0x6E, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .add },
    .{ .op = 0x6F, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .add_sat, .sign = .signed },
    .{ .op = 0x70, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .add_sat, .sign = .unsigned },
    .{ .op = 0x71, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .sub },
    .{ .op = 0x72, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .sub_sat, .sign = .signed },
    .{ .op = 0x73, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .sub_sat, .sign = .unsigned },
    .{ .op = 0x76, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .min, .sign = .signed },
    .{ .op = 0x77, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .min, .sign = .unsigned },
    .{ .op = 0x78, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .max, .sign = .signed },
    .{ .op = 0x79, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .max, .sign = .unsigned },
    .{ .op = 0x7B, .imm = .none, .shape = .binary, .lane = .i8x16, .family = .avgr_u },

    // ---- extadd_pairwise（widening 加算）----
    .{ .op = 0x7C, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extadd_pairwise_s },
    .{ .op = 0x7D, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extadd_pairwise_u },
    .{ .op = 0x7E, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extadd_pairwise_s },
    .{ .op = 0x7F, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extadd_pairwise_u },

    // ---- i16x8 ----
    .{ .op = 0x80, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .abs },
    .{ .op = 0x81, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .neg },
    .{ .op = 0x82, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .q15mulr_sat_s },
    .{ .op = 0x83, .imm = .none, .shape = .reduce, .lane = .i16x8, .family = .all_true },
    .{ .op = 0x84, .imm = .none, .shape = .reduce, .lane = .i16x8, .family = .bitmask },
    .{ .op = 0x85, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .narrow_s }, // i16x8.narrow_i32x4_s
    .{ .op = 0x86, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .narrow_u }, // i16x8.narrow_i32x4_u
    .{ .op = 0x87, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extend_low_s }, // i16x8.extend_low_i8x16_s
    .{ .op = 0x88, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extend_high_s }, // i16x8.extend_high_i8x16_s
    .{ .op = 0x89, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extend_low_u }, // i16x8.extend_low_i8x16_u
    .{ .op = 0x8A, .imm = .none, .shape = .unary, .lane = .i16x8, .family = .extend_high_u }, // i16x8.extend_high_i8x16_u
    .{ .op = 0x8B, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .shl },
    .{ .op = 0x8C, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .shr_s },
    .{ .op = 0x8D, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .shr_u },
    .{ .op = 0x8E, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .add },
    .{ .op = 0x8F, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .add_sat, .sign = .signed },
    .{ .op = 0x90, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .add_sat, .sign = .unsigned },
    .{ .op = 0x91, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .sub },
    .{ .op = 0x92, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .sub_sat, .sign = .signed },
    .{ .op = 0x93, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .sub_sat, .sign = .unsigned },
    .{ .op = 0x95, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .mul },
    .{ .op = 0x96, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .min, .sign = .signed },
    .{ .op = 0x97, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .min, .sign = .unsigned },
    .{ .op = 0x98, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .max, .sign = .signed },
    .{ .op = 0x99, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .max, .sign = .unsigned },
    .{ .op = 0x9B, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .avgr_u },

    // ---- extmul（widening 乗算）i16x8 = i8x16 × i8x16 ----
    .{ .op = 0x9C, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .extmul_low_s },
    .{ .op = 0x9D, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .extmul_high_s },
    .{ .op = 0x9E, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .extmul_low_u },
    .{ .op = 0x9F, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .extmul_high_u },

    // ---- i32x4 ----
    .{ .op = 0xA0, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .abs },
    .{ .op = 0xA1, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .neg },
    .{ .op = 0xA3, .imm = .none, .shape = .reduce, .lane = .i32x4, .family = .all_true },
    .{ .op = 0xA4, .imm = .none, .shape = .reduce, .lane = .i32x4, .family = .bitmask },
    .{ .op = 0xA7, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extend_low_s }, // i32x4.extend_low_i16x8_s
    .{ .op = 0xA8, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extend_high_s }, // i32x4.extend_high_i16x8_s
    .{ .op = 0xA9, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extend_low_u }, // i32x4.extend_low_i16x8_u
    .{ .op = 0xAA, .imm = .none, .shape = .unary, .lane = .i32x4, .family = .extend_high_u }, // i32x4.extend_high_i16x8_u
    .{ .op = 0xAB, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .shl },
    .{ .op = 0xAC, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .shr_s },
    .{ .op = 0xAD, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .shr_u },
    .{ .op = 0xAE, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .add },
    .{ .op = 0xB1, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .sub },
    .{ .op = 0xB5, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .mul },
    .{ .op = 0xB6, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .min, .sign = .signed },
    .{ .op = 0xB7, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .min, .sign = .unsigned },
    .{ .op = 0xB8, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .max, .sign = .signed },
    .{ .op = 0xB9, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .max, .sign = .unsigned },
    .{ .op = 0xBA, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .dot_i16x8_s },

    // ---- extmul（widening 乗算）i32x4 = i16x8 × i16x8 ----
    .{ .op = 0xBC, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .extmul_low_s },
    .{ .op = 0xBD, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .extmul_high_s },
    .{ .op = 0xBE, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .extmul_low_u },
    .{ .op = 0xBF, .imm = .none, .shape = .binary, .lane = .i32x4, .family = .extmul_high_u },

    // ---- i64x2 ----
    .{ .op = 0xC0, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .abs },
    .{ .op = 0xC1, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .neg },
    .{ .op = 0xC3, .imm = .none, .shape = .reduce, .lane = .i64x2, .family = .all_true },
    .{ .op = 0xC4, .imm = .none, .shape = .reduce, .lane = .i64x2, .family = .bitmask },
    .{ .op = 0xC7, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .extend_low_s }, // i64x2.extend_low_i32x4_s
    .{ .op = 0xC8, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .extend_high_s }, // i64x2.extend_high_i32x4_s
    .{ .op = 0xC9, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .extend_low_u }, // i64x2.extend_low_i32x4_u
    .{ .op = 0xCA, .imm = .none, .shape = .unary, .lane = .i64x2, .family = .extend_high_u }, // i64x2.extend_high_i32x4_u
    .{ .op = 0xCB, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .shl },
    .{ .op = 0xCC, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .shr_s },
    .{ .op = 0xCD, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .shr_u },
    .{ .op = 0xCE, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .add },
    .{ .op = 0xD1, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .sub },
    .{ .op = 0xD5, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .mul },
    .{ .op = 0xD6, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .eq },
    .{ .op = 0xD7, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .ne },
    .{ .op = 0xD8, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .lt, .sign = .signed },
    .{ .op = 0xD9, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .gt, .sign = .signed },
    .{ .op = 0xDA, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .le, .sign = .signed },
    .{ .op = 0xDB, .imm = .none, .shape = .cmp, .lane = .i64x2, .family = .ge, .sign = .signed },

    // ---- extmul（widening 乗算）i64x2 = i32x4 × i32x4 ----
    .{ .op = 0xDC, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .extmul_low_s },
    .{ .op = 0xDD, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .extmul_high_s },
    .{ .op = 0xDE, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .extmul_low_u },
    .{ .op = 0xDF, .imm = .none, .shape = .binary, .lane = .i64x2, .family = .extmul_high_u },

    // ---- f32x4 ----
    .{ .op = 0x67, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .ceil },
    .{ .op = 0x68, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .floor },
    .{ .op = 0x69, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .trunc },
    .{ .op = 0x6A, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .nearest },
    .{ .op = 0xE0, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .abs },
    .{ .op = 0xE1, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .neg },
    .{ .op = 0xE3, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .sqrt },
    .{ .op = 0xE4, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .add },
    .{ .op = 0xE5, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .sub },
    .{ .op = 0xE6, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .mul },
    .{ .op = 0xE7, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .div },
    .{ .op = 0xE8, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .min },
    .{ .op = 0xE9, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .max },
    .{ .op = 0xEA, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .pmin },
    .{ .op = 0xEB, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .pmax },

    // ---- f64x2 ----
    .{ .op = 0x74, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .ceil },
    .{ .op = 0x75, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .floor },
    .{ .op = 0x7A, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .trunc },
    .{ .op = 0x94, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .nearest },
    .{ .op = 0xEC, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .abs },
    .{ .op = 0xED, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .neg },
    .{ .op = 0xEF, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .sqrt },
    .{ .op = 0xF0, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .add },
    .{ .op = 0xF1, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .sub },
    .{ .op = 0xF2, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .mul },
    .{ .op = 0xF3, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .div },
    .{ .op = 0xF4, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .min },
    .{ .op = 0xF5, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .max },
    .{ .op = 0xF6, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .pmin },
    .{ .op = 0xF7, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .pmax },
    .{ .op = 0xF8, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .trunc_sat_s }, // i32x4.trunc_sat_f32x4_s
    .{ .op = 0xF9, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .trunc_sat_u }, // i32x4.trunc_sat_f32x4_u
    .{ .op = 0xFA, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .convert_s }, // f32x4.convert_i32x4_s
    .{ .op = 0xFB, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .convert_u }, // f32x4.convert_i32x4_u
    .{ .op = 0xFC, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .trunc_sat_s }, // i32x4.trunc_sat_f64x2_s_zero
    .{ .op = 0xFD, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .trunc_sat_u }, // i32x4.trunc_sat_f64x2_u_zero
    .{ .op = 0xFE, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .convert_s }, // f64x2.convert_low_i32x4_s
    .{ .op = 0xFF, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .convert_u }, // f64x2.convert_low_i32x4_u

    // ---- relaxed SIMD（決定的プロファイル）0x100–0x113 ----
    // 決定的デフォルトは非 relaxed 版と同値（swizzle/trunc/laneselect/min-max/q15mulr）。
    .{ .op = 0x100, .imm = .none, .shape = .swizzle, .lane = .i8x16 }, // i8x16.relaxed_swizzle
    .{ .op = 0x101, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .trunc_sat_s }, // i32x4.relaxed_trunc_f32x4_s
    .{ .op = 0x102, .imm = .none, .shape = .unary, .lane = .f32x4, .family = .trunc_sat_u }, // i32x4.relaxed_trunc_f32x4_u
    .{ .op = 0x103, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .trunc_sat_s }, // i32x4.relaxed_trunc_f64x2_s_zero
    .{ .op = 0x104, .imm = .none, .shape = .unary, .lane = .f64x2, .family = .trunc_sat_u }, // i32x4.relaxed_trunc_f64x2_u_zero
    .{ .op = 0x105, .imm = .none, .shape = .ternary, .lane = .f32x4, .family = .relaxed_madd }, // f32x4.relaxed_madd
    .{ .op = 0x106, .imm = .none, .shape = .ternary, .lane = .f32x4, .family = .relaxed_nmadd }, // f32x4.relaxed_nmadd
    .{ .op = 0x107, .imm = .none, .shape = .ternary, .lane = .f64x2, .family = .relaxed_madd }, // f64x2.relaxed_madd
    .{ .op = 0x108, .imm = .none, .shape = .ternary, .lane = .f64x2, .family = .relaxed_nmadd }, // f64x2.relaxed_nmadd
    .{ .op = 0x109, .imm = .none, .shape = .ternary, .lane = .i8x16, .family = .bitselect }, // i8x16.relaxed_laneselect
    .{ .op = 0x10A, .imm = .none, .shape = .ternary, .lane = .i16x8, .family = .bitselect }, // i16x8.relaxed_laneselect
    .{ .op = 0x10B, .imm = .none, .shape = .ternary, .lane = .i32x4, .family = .bitselect }, // i32x4.relaxed_laneselect
    .{ .op = 0x10C, .imm = .none, .shape = .ternary, .lane = .i64x2, .family = .bitselect }, // i64x2.relaxed_laneselect
    .{ .op = 0x10D, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .min }, // f32x4.relaxed_min
    .{ .op = 0x10E, .imm = .none, .shape = .binary, .lane = .f32x4, .family = .max }, // f32x4.relaxed_max
    .{ .op = 0x10F, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .min }, // f64x2.relaxed_min
    .{ .op = 0x110, .imm = .none, .shape = .binary, .lane = .f64x2, .family = .max }, // f64x2.relaxed_max
    .{ .op = 0x111, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .q15mulr_sat_s }, // i16x8.relaxed_q15mulr_s
    .{ .op = 0x112, .imm = .none, .shape = .binary, .lane = .i16x8, .family = .dot_i7x16_s }, // i16x8.relaxed_dot_i8x16_i7x16_s
    .{ .op = 0x113, .imm = .none, .shape = .ternary, .lane = .i32x4, .family = .dot_i7x16_add_s }, // i32x4.relaxed_dot_i8x16_i7x16_add_s
};

/// サブオペコードから表エントリを引く（comptime で最大サブオペコード+1 サイズの
/// 索引表を展開）。0x100 以降（relaxed SIMD）も引ける。未定義サブオペコードは null。
pub fn simdDef(op: u32) ?*const SimdDef {
    const lookup = comptime blk: {
        var max_op: usize = 0;
        for (simd_table) |d| {
            if (d.op > max_op) max_op = d.op;
        }
        var idx: [max_op + 1]?usize = @as([max_op + 1]?usize, @splat(null));
        for (simd_table, 0..) |d, i| {
            if (idx[d.op] != null) @compileError("duplicate SIMD subopcode in simd_table");
            idx[d.op] = i;
        }
        break :blk idx;
    };
    if (op >= lookup.len) return null;
    const i = lookup[op] orelse return null;
    return &simd_table[i];
}

/// デコード済みの 1 命令。
///
/// block / loop / if は対応する end / else のリストインデックスを保持する
/// （デコード時に解決済み）。これにより実行時の分岐が直接インデックスに
/// ジャンプでき、Interpreter の制御スタックも単純になる。
pub const Instruction = union(enum) {
    // control
    unreachable_,
    nop,
    block: Block,
    loop: Loop,
    if_: If,
    else_,
    end,
    br: u32,
    br_if: u32,
    br_table: BrTable,
    return_,
    call: u32,
    call_indirect: CallIndirect,
    return_call: u32,
    return_call_indirect: CallIndirect,
    /// call_ref（0x14）: 型付き関数参照を呼び出す。即値は期待する型インデックス。
    call_ref: u32,
    /// return_call_ref（0x15）: call_ref の末尾呼び出し版。
    return_call_ref: u32,

    // exception handling
    /// throw（0x08）: タグインデックス。
    throw: u32,
    /// throw_ref（0x0A）: スタック上の exnref を投げる。
    throw_ref,
    /// try_table（0x1F）。
    try_table: TryTable,

    // parametric
    drop,
    select,
    /// 型付き select（0x1C）。参照型を含む単一値型。
    select_t: ValType,

    // reference
    /// ref.null の即値（ヒープ型）。
    ref_null: HeapType,
    ref_is_null,
    ref_func: u32,
    /// ref.eq（0xD3）: 2 つの参照の同一性比較（i32 を返す）。
    ref_eq,
    /// ref.as_non_null（0xD4）: null なら trap、非 null ならそのまま。
    ref_as_non_null,
    /// br_on_null（0xD5）: null なら labelidx へ分岐。
    br_on_null: u32,
    /// br_on_non_null（0xD6）: 非 null なら labelidx へ分岐。
    br_on_non_null: u32,

    // GC（0xFB プリフィックス）
    struct_new: u32,
    struct_new_default: u32,
    struct_get: StructField,
    struct_get_s: StructField,
    struct_get_u: StructField,
    struct_set: StructField,
    array_new: u32,
    array_new_default: u32,
    array_new_fixed: ArrayNewFixed,
    array_get: u32,
    array_get_s: u32,
    array_get_u: u32,
    array_set: u32,
    array_len,
    array_fill: u32,
    array_copy: ArrayCopy,
    ref_test: HeapType,
    ref_test_null: HeapType,
    ref_cast: HeapType,
    ref_cast_null: HeapType,
    br_on_cast: CastBranch,
    br_on_cast_fail: CastBranch,
    any_convert_extern,
    extern_convert_any,
    ref_i31,
    i31_get_s,
    i31_get_u,

    // table
    table_get: u32,
    table_set: u32,

    // variable
    local_get: u32,
    local_set: u32,
    local_tee: u32,
    global_get: u32,
    global_set: u32,

    // memory load/store
    i32_load: MemArg,
    i64_load: MemArg,
    f32_load: MemArg,
    f64_load: MemArg,
    i32_load8_s: MemArg,
    i32_load8_u: MemArg,
    i32_load16_s: MemArg,
    i32_load16_u: MemArg,
    i64_load8_s: MemArg,
    i64_load8_u: MemArg,
    i64_load16_s: MemArg,
    i64_load16_u: MemArg,
    i64_load32_s: MemArg,
    i64_load32_u: MemArg,
    i32_store: MemArg,
    i64_store: MemArg,
    f32_store: MemArg,
    f64_store: MemArg,
    i32_store8: MemArg,
    i32_store16: MemArg,
    i64_store8: MemArg,
    i64_store16: MemArg,
    i64_store32: MemArg,
    memory_size: u32,
    memory_grow: u32,
    memory_fill: MemoryFill,
    memory_copy: MemoryCopy,
    memory_init: MemoryInit,
    data_drop: u32,
    table_grow: u32,
    table_size: u32,
    table_fill: u32,
    table_init: TableInit,
    elem_drop: u32,
    table_copy: TableCopy,

    // constant
    i32_const: i32,
    i64_const: i64,
    f32_const: f32,
    f64_const: f64,

    // i32 comparison
    i32_eqz,
    i32_eq,
    i32_ne,
    i32_lt_s,
    i32_lt_u,
    i32_gt_s,
    i32_gt_u,
    i32_le_s,
    i32_le_u,
    i32_ge_s,
    i32_ge_u,

    // i64 comparison
    i64_eqz,
    i64_eq,
    i64_ne,
    i64_lt_s,
    i64_lt_u,
    i64_gt_s,
    i64_gt_u,
    i64_le_s,
    i64_le_u,
    i64_ge_s,
    i64_ge_u,

    // f32 comparison
    f32_eq,
    f32_ne,
    f32_lt,
    f32_gt,
    f32_le,
    f32_ge,

    // f64 comparison
    f64_eq,
    f64_ne,
    f64_lt,
    f64_gt,
    f64_le,
    f64_ge,

    // i32 arithmetic
    i32_clz,
    i32_ctz,
    i32_popcnt,
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_s,
    i32_div_u,
    i32_rem_s,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_s,
    i32_shr_u,
    i32_rotl,
    i32_rotr,

    // i64 arithmetic
    i64_clz,
    i64_ctz,
    i64_popcnt,
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_s,
    i64_div_u,
    i64_rem_s,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_s,
    i64_shr_u,
    i64_rotl,
    i64_rotr,

    // f32 arithmetic
    f32_abs,
    f32_neg,
    f32_ceil,
    f32_floor,
    f32_trunc,
    f32_nearest,
    f32_sqrt,
    f32_add,
    f32_sub,
    f32_mul,
    f32_div,
    f32_min,
    f32_max,
    f32_copysign,

    // f64 arithmetic
    f64_abs,
    f64_neg,
    f64_ceil,
    f64_floor,
    f64_trunc,
    f64_nearest,
    f64_sqrt,
    f64_add,
    f64_sub,
    f64_mul,
    f64_div,
    f64_min,
    f64_max,
    f64_copysign,

    // conversions
    i32_wrap_i64,
    i32_trunc_f32_s,
    i32_trunc_f32_u,
    i32_trunc_f64_s,
    i32_trunc_f64_u,
    i64_extend_i32_s,
    i64_extend_i32_u,
    i64_trunc_f32_s,
    i64_trunc_f32_u,
    i64_trunc_f64_s,
    i64_trunc_f64_u,
    f32_convert_i32_s,
    f32_convert_i32_u,
    f32_convert_i64_s,
    f32_convert_i64_u,
    f32_demote_f64,
    f64_convert_i32_s,
    f64_convert_i32_u,
    f64_convert_i64_s,
    f64_convert_i64_u,
    f64_promote_f32,
    i32_reinterpret_f32,
    i64_reinterpret_f64,
    f32_reinterpret_i32,
    f64_reinterpret_i64,
    i32_extend8_s,
    i32_extend16_s,
    i64_extend8_s,
    i64_extend16_s,
    i64_extend32_s,
    i32_trunc_sat_f32_s,
    i32_trunc_sat_f32_u,
    i32_trunc_sat_f64_s,
    i32_trunc_sat_f64_u,
    i64_trunc_sat_f32_s,
    i64_trunc_sat_f32_u,
    i64_trunc_sat_f64_s,
    i64_trunc_sat_f64_u,

    // SIMD
    simd: SimdInstr,
};

/// 命令列（生バイト）をデコードし、命令リストを返す。
/// すべてのメモリは `alloc` から確保する（呼び出し側で解放）。
pub fn decode(alloc: std.mem.Allocator, code: []const u8) Error![]Instruction {
    var r = Reader.init(code);
    var list = std.ArrayList(Instruction).empty;

    const Kind = enum { func, block, loop, if_, try_table };
    const Open = struct { idx: u32, kind: Kind };
    var blocks = std.ArrayList(Open).empty;
    defer blocks.deinit(alloc);
    // 関数本体は暗黙のブロックなので、終端の end を受け止める sentinel を積む。
    try blocks.append(alloc, .{ .idx = 0, .kind = .func });

    while (!r.eof()) {
        const op = try r.readByte();
        switch (op) {
            0x02, 0x03, 0x04 => {
                const bt = try readBlockType(&r);
                const kind: Kind = switch (op) {
                    0x02 => .block,
                    0x03 => .loop,
                    0x04 => .if_,
                    else => unreachable,
                };
                const idx: u32 = @intCast(list.items.len);
                try blocks.append(alloc, .{ .idx = idx, .kind = kind });
                switch (kind) {
                    .block => try list.append(alloc, .{ .block = .{ .block_type = bt, .end = 0 } }),
                    .loop => try list.append(alloc, .{ .loop = .{ .block_type = bt, .end = 0 } }),
                    .if_ => try list.append(alloc, .{ .if_ = .{ .block_type = bt, .else_ = null, .end = 0 } }),
                    .func, .try_table => unreachable,
                }
            },
            0x1F => { // try_table
                const bt = try readBlockType(&r);
                const catch_count = try r.readUleb32();
                var catches = std.ArrayList(Catch).empty;
                defer catches.deinit(alloc);
                var ci: u32 = 0;
                while (ci < catch_count) : (ci += 1) {
                    const ckind = try r.readByte();
                    switch (ckind) {
                        0x00 => try catches.append(alloc, .{ .kind = .catch_, .tag = try r.readUleb32(), .label = try r.readUleb32() }),
                        0x01 => try catches.append(alloc, .{ .kind = .catch_ref, .tag = try r.readUleb32(), .label = try r.readUleb32() }),
                        0x02 => try catches.append(alloc, .{ .kind = .catch_all, .label = try r.readUleb32() }),
                        0x03 => try catches.append(alloc, .{ .kind = .catch_all_ref, .label = try r.readUleb32() }),
                        else => return error.UnsupportedOpcode,
                    }
                }
                const catches_slice = try catches.toOwnedSlice(alloc);
                const idx: u32 = @intCast(list.items.len);
                try blocks.append(alloc, .{ .idx = idx, .kind = .try_table });
                try list.append(alloc, .{ .try_table = .{ .block_type = bt, .catches = catches_slice, .end = 0 } });
            },
            0x05 => { // else: 直近の if を閉じる
                if (blocks.items.len == 0) return error.UnexpectedElse;
                const top = &blocks.items[blocks.items.len - 1];
                if (top.kind != .if_) return error.UnexpectedElse;
                list.items[top.idx].if_.else_ = @intCast(list.items.len);
                try list.append(alloc, .else_);
            },
            0x0B => { // end
                if (blocks.items.len == 0) return error.ExtraEnd;
                const ob = blocks.pop().?;
                const end_idx: u32 = @intCast(list.items.len);
                switch (ob.kind) {
                    .func => {}, // 関数本体の終端
                    .block => list.items[ob.idx].block.end = end_idx,
                    .loop => list.items[ob.idx].loop.end = end_idx,
                    .if_ => list.items[ob.idx].if_.end = end_idx,
                    .try_table => list.items[ob.idx].try_table.end = end_idx,
                }
                try list.append(alloc, .end);
            },
            else => try list.append(alloc, try decodeSimple(alloc, op, &r)),
        }
    }
    if (blocks.items.len != 0) return error.UnterminatedBlock;
    return list.toOwnedSlice(alloc);
}

fn readBlockType(r: *Reader) Error!BlockType {
    const b = try r.peekByte();
    if (b == 0x40) {
        _ = try r.readByte();
        return .empty;
    }
    // 値型の先頭バイト（数値・v128・参照型リード 0x63/0x64・抽象ヒープ型 0x69..0x74）。
    const is_valtype_lead = switch (b) {
        0x7B...0x7F, 0x63, 0x64, 0x69...0x74 => true,
        else => false,
    };
    if (is_valtype_lead) {
        return .{ .value = try readValType(r) };
    }
    // それ以外は s33 の type index（多値ブロック）。先頭バイトも含めて LEB として読む。
    // 負値は不正なブロック型。
    const ti = try r.readSleb33();
    if (ti < 0) return error.UnsupportedBlockType;
    return .{ .type_idx = @intCast(ti) };
}

fn readMemArg(r: *Reader) Error!MemArg {
    const align_flags = try r.readUleb32();
    // multi-memory: align の bit6 (0x40) は「メモリ番号あり」フラグ。
    // 符号化順序は align → memidx → offset（memidx は offset より先）。
    // 実効 align は下位 6 ビット。memidx は u32 LEB。
    const mem_idx: u32 = if (align_flags & 0x40 != 0) try r.readUleb32() else 0;
    const offset = try r.readUleb64();
    return .{ .alignment = align_flags & 0x3F, .offset = offset, .mem_idx = mem_idx };
}

fn readF32(r: *Reader) Error!f32 {
    const b = try r.readBytes(4);
    return @bitCast(std.mem.readInt(u32, b[0..4], .little));
}

fn readF64(r: *Reader) Error!f64 {
    const b = try r.readBytes(8);
    return @bitCast(std.mem.readInt(u64, b[0..8], .little));
}

fn decodeSimple(alloc: std.mem.Allocator, op: u8, r: *Reader) Error!Instruction {
    return switch (op) {
        // control (制御構造は decode() 側で処理)
        0x00 => .unreachable_,
        0x01 => .nop,
        0x08 => .{ .throw = try r.readUleb32() },
        0x0A => .throw_ref,
        0x0C => .{ .br = try r.readUleb32() },
        0x0D => .{ .br_if = try r.readUleb32() },
        0x0E => br_table: {
            const count = try r.readUleb32();
            const labels = try alloc.alloc(u32, count);
            for (labels) |*l| l.* = try r.readUleb32();
            break :br_table .{ .br_table = .{ .labels = labels, .default = try r.readUleb32() } };
        },
        0x0F => .return_,
        0x10 => .{ .call = try r.readUleb32() },
        0x11 => .{ .call_indirect = .{
            .type_idx = try r.readUleb32(),
            .table_idx = try r.readUleb32(),
        } },
        0x12 => .{ .return_call = try r.readUleb32() },
        0x13 => .{ .return_call_indirect = .{
            .type_idx = try r.readUleb32(),
            .table_idx = try r.readUleb32(),
        } },
        0x14 => .{ .call_ref = try r.readUleb32() },
        0x15 => .{ .return_call_ref = try r.readUleb32() },

        // parametric
        0x1A => .drop,
        0x1B => .select,
        0x1C => blk: {
            const n = try r.readUleb32();
            if (n != 1) return error.UnsupportedOpcode; // 2.0 では長さ 1 のみ
            break :blk .{ .select_t = try readValType(r) };
        },

        // variable
        0x20 => .{ .local_get = try r.readUleb32() },
        0x21 => .{ .local_set = try r.readUleb32() },
        0x22 => .{ .local_tee = try r.readUleb32() },
        0x23 => .{ .global_get = try r.readUleb32() },
        0x24 => .{ .global_set = try r.readUleb32() },

        // table
        0x25 => .{ .table_get = try r.readUleb32() },
        0x26 => .{ .table_set = try r.readUleb32() },

        // reference
        0xD0 => .{ .ref_null = try value.readHeapType(r) },
        0xD1 => .ref_is_null,
        0xD2 => .{ .ref_func = try r.readUleb32() },
        0xD3 => .ref_eq,
        0xD4 => .ref_as_non_null,
        0xD5 => .{ .br_on_null = try r.readUleb32() },
        0xD6 => .{ .br_on_non_null = try r.readUleb32() },

        // GC（0xFB プリフィックス）
        0xFB => blk: {
            const sub = try r.readUleb32();
            break :blk switch (sub) {
                0x00 => .{ .struct_new = try r.readUleb32() },
                0x01 => .{ .struct_new_default = try r.readUleb32() },
                0x02 => .{ .struct_get = .{ .type_idx = try r.readUleb32(), .field_idx = try r.readUleb32() } },
                0x03 => .{ .struct_get_s = .{ .type_idx = try r.readUleb32(), .field_idx = try r.readUleb32() } },
                0x04 => .{ .struct_get_u = .{ .type_idx = try r.readUleb32(), .field_idx = try r.readUleb32() } },
                0x05 => .{ .struct_set = .{ .type_idx = try r.readUleb32(), .field_idx = try r.readUleb32() } },
                0x06 => .{ .array_new = try r.readUleb32() },
                0x07 => .{ .array_new_default = try r.readUleb32() },
                0x08 => .{ .array_new_fixed = .{ .type_idx = try r.readUleb32(), .count = try r.readUleb32() } },
                // array.new_data / array.new_elem はスコープ外。
                0x09, 0x0A => error.UnsupportedOpcode,
                0x0B => .{ .array_get = try r.readUleb32() },
                0x0C => .{ .array_get_s = try r.readUleb32() },
                0x0D => .{ .array_get_u = try r.readUleb32() },
                0x0E => .{ .array_set = try r.readUleb32() },
                0x0F => .array_len,
                0x10 => .{ .array_fill = try r.readUleb32() },
                0x11 => .{ .array_copy = .{ .dst_type_idx = try r.readUleb32(), .src_type_idx = try r.readUleb32() } },
                // array.init_data / array.init_elem はスコープ外。
                0x12, 0x13 => error.UnsupportedOpcode,
                0x14 => .{ .ref_test = try value.readHeapType(r) },
                0x15 => .{ .ref_test_null = try value.readHeapType(r) },
                0x16 => .{ .ref_cast = try value.readHeapType(r) },
                0x17 => .{ .ref_cast_null = try value.readHeapType(r) },
                0x18, 0x19 => blk2: {
                    const castop = try r.readUleb32();
                    if (castop > 3) return error.UnsupportedOpcode;
                    const label = try r.readUleb32();
                    const ht1 = try value.readHeapType(r);
                    const ht2 = try value.readHeapType(r);
                    const payload: CastBranch = .{
                        .label = label,
                        .src_nullable = (castop & 1) != 0,
                        .dst_nullable = (castop & 2) != 0,
                        .src_heap = ht1,
                        .dst_heap = ht2,
                    };
                    break :blk2 if (sub == 0x18) .{ .br_on_cast = payload } else .{ .br_on_cast_fail = payload };
                },
                0x1A => .any_convert_extern,
                0x1B => .extern_convert_any,
                0x1C => .ref_i31,
                0x1D => .i31_get_s,
                0x1E => .i31_get_u,
                else => return error.UnsupportedOpcode,
            };
        },

        // memory load
        0x28 => .{ .i32_load = try readMemArg(r) },
        0x29 => .{ .i64_load = try readMemArg(r) },
        0x2A => .{ .f32_load = try readMemArg(r) },
        0x2B => .{ .f64_load = try readMemArg(r) },
        0x2C => .{ .i32_load8_s = try readMemArg(r) },
        0x2D => .{ .i32_load8_u = try readMemArg(r) },
        0x2E => .{ .i32_load16_s = try readMemArg(r) },
        0x2F => .{ .i32_load16_u = try readMemArg(r) },
        0x30 => .{ .i64_load8_s = try readMemArg(r) },
        0x31 => .{ .i64_load8_u = try readMemArg(r) },
        0x32 => .{ .i64_load16_s = try readMemArg(r) },
        0x33 => .{ .i64_load16_u = try readMemArg(r) },
        0x34 => .{ .i64_load32_s = try readMemArg(r) },
        0x35 => .{ .i64_load32_u = try readMemArg(r) },
        0x36 => .{ .i32_store = try readMemArg(r) },
        0x37 => .{ .i64_store = try readMemArg(r) },
        0x38 => .{ .f32_store = try readMemArg(r) },
        0x39 => .{ .f64_store = try readMemArg(r) },
        0x3A => .{ .i32_store8 = try readMemArg(r) },
        0x3B => .{ .i32_store16 = try readMemArg(r) },
        0x3C => .{ .i64_store8 = try readMemArg(r) },
        0x3D => .{ .i64_store16 = try readMemArg(r) },
        0x3E => .{ .i64_store32 = try readMemArg(r) },
        0x3F => .{ .memory_size = try r.readUleb32() },
        0x40 => .{ .memory_grow = try r.readUleb32() },

        // constant
        0x41 => .{ .i32_const = try r.readSleb32() },
        0x42 => .{ .i64_const = try r.readSleb64() },
        0x43 => .{ .f32_const = try readF32(r) },
        0x44 => .{ .f64_const = try readF64(r) },

        // i32 comparison
        0x45 => .i32_eqz,
        0x46 => .i32_eq,
        0x47 => .i32_ne,
        0x48 => .i32_lt_s,
        0x49 => .i32_lt_u,
        0x4A => .i32_gt_s,
        0x4B => .i32_gt_u,
        0x4C => .i32_le_s,
        0x4D => .i32_le_u,
        0x4E => .i32_ge_s,
        0x4F => .i32_ge_u,

        // i64 comparison
        0x50 => .i64_eqz,
        0x51 => .i64_eq,
        0x52 => .i64_ne,
        0x53 => .i64_lt_s,
        0x54 => .i64_lt_u,
        0x55 => .i64_gt_s,
        0x56 => .i64_gt_u,
        0x57 => .i64_le_s,
        0x58 => .i64_le_u,
        0x59 => .i64_ge_s,
        0x5A => .i64_ge_u,

        // f32 comparison
        0x5B => .f32_eq,
        0x5C => .f32_ne,
        0x5D => .f32_lt,
        0x5E => .f32_gt,
        0x5F => .f32_le,
        0x60 => .f32_ge,

        // f64 comparison
        0x61 => .f64_eq,
        0x62 => .f64_ne,
        0x63 => .f64_lt,
        0x64 => .f64_gt,
        0x65 => .f64_le,
        0x66 => .f64_ge,

        // i32 arithmetic
        0x67 => .i32_clz,
        0x68 => .i32_ctz,
        0x69 => .i32_popcnt,
        0x6A => .i32_add,
        0x6B => .i32_sub,
        0x6C => .i32_mul,
        0x6D => .i32_div_s,
        0x6E => .i32_div_u,
        0x6F => .i32_rem_s,
        0x70 => .i32_rem_u,
        0x71 => .i32_and,
        0x72 => .i32_or,
        0x73 => .i32_xor,
        0x74 => .i32_shl,
        0x75 => .i32_shr_s,
        0x76 => .i32_shr_u,
        0x77 => .i32_rotl,
        0x78 => .i32_rotr,

        // i64 arithmetic
        0x79 => .i64_clz,
        0x7A => .i64_ctz,
        0x7B => .i64_popcnt,
        0x7C => .i64_add,
        0x7D => .i64_sub,
        0x7E => .i64_mul,
        0x7F => .i64_div_s,
        0x80 => .i64_div_u,
        0x81 => .i64_rem_s,
        0x82 => .i64_rem_u,
        0x83 => .i64_and,
        0x84 => .i64_or,
        0x85 => .i64_xor,
        0x86 => .i64_shl,
        0x87 => .i64_shr_s,
        0x88 => .i64_shr_u,
        0x89 => .i64_rotl,
        0x8A => .i64_rotr,

        // f32 arithmetic
        0x8B => .f32_abs,
        0x8C => .f32_neg,
        0x8D => .f32_ceil,
        0x8E => .f32_floor,
        0x8F => .f32_trunc,
        0x90 => .f32_nearest,
        0x91 => .f32_sqrt,
        0x92 => .f32_add,
        0x93 => .f32_sub,
        0x94 => .f32_mul,
        0x95 => .f32_div,
        0x96 => .f32_min,
        0x97 => .f32_max,
        0x98 => .f32_copysign,

        // f64 arithmetic
        0x99 => .f64_abs,
        0x9A => .f64_neg,
        0x9B => .f64_ceil,
        0x9C => .f64_floor,
        0x9D => .f64_trunc,
        0x9E => .f64_nearest,
        0x9F => .f64_sqrt,
        0xA0 => .f64_add,
        0xA1 => .f64_sub,
        0xA2 => .f64_mul,
        0xA3 => .f64_div,
        0xA4 => .f64_min,
        0xA5 => .f64_max,
        0xA6 => .f64_copysign,

        // conversions
        0xA7 => .i32_wrap_i64,
        0xA8 => .i32_trunc_f32_s,
        0xA9 => .i32_trunc_f32_u,
        0xAA => .i32_trunc_f64_s,
        0xAB => .i32_trunc_f64_u,
        0xAC => .i64_extend_i32_s,
        0xAD => .i64_extend_i32_u,
        0xAE => .i64_trunc_f32_s,
        0xAF => .i64_trunc_f32_u,
        0xB0 => .i64_trunc_f64_s,
        0xB1 => .i64_trunc_f64_u,
        0xB2 => .f32_convert_i32_s,
        0xB3 => .f32_convert_i32_u,
        0xB4 => .f32_convert_i64_s,
        0xB5 => .f32_convert_i64_u,
        0xB6 => .f32_demote_f64,
        0xB7 => .f64_convert_i32_s,
        0xB8 => .f64_convert_i32_u,
        0xB9 => .f64_convert_i64_s,
        0xBA => .f64_convert_i64_u,
        0xBB => .f64_promote_f32,
        0xBC => .i32_reinterpret_f32,
        0xBD => .i64_reinterpret_f64,
        0xBE => .f32_reinterpret_i32,
        0xBF => .f64_reinterpret_i64,
        0xC0 => .i32_extend8_s,
        0xC1 => .i32_extend16_s,
        0xC2 => .i64_extend8_s,
        0xC3 => .i64_extend16_s,
        0xC4 => .i64_extend32_s,

        // bulk memory (0xFC プリフィックス)
        0xFC => blk: {
            const sub = try r.readUleb32();
            break :blk switch (sub) {
                0x00 => .i32_trunc_sat_f32_s,
                0x01 => .i32_trunc_sat_f32_u,
                0x02 => .i32_trunc_sat_f64_s,
                0x03 => .i32_trunc_sat_f64_u,
                0x04 => .i64_trunc_sat_f32_s,
                0x05 => .i64_trunc_sat_f32_u,
                0x06 => .i64_trunc_sat_f64_s,
                0x07 => .i64_trunc_sat_f64_u,
                0x08 => .{ .memory_init = .{ .data_idx = try r.readUleb32(), .mem_idx = try r.readUleb32() } },
                0x09 => .{ .data_drop = try r.readUleb32() },
                0x0A => .{ .memory_copy = .{ .dst = try r.readUleb32(), .src = try r.readUleb32() } }, // memory.copy (dst memidx, src memidx)
                0x0B => .{ .memory_fill = .{ .mem_idx = try r.readUleb32() } }, // memory.fill (memidx)
                0x0C => .{ .table_init = .{ .elem_idx = try r.readUleb32(), .table_idx = try r.readUleb32() } },
                0x0D => .{ .elem_drop = try r.readUleb32() },
                0x0E => .{ .table_copy = .{ .dst = try r.readUleb32(), .src = try r.readUleb32() } },
                0x0F => .{ .table_grow = try r.readUleb32() },
                0x10 => .{ .table_size = try r.readUleb32() },
                0x11 => .{ .table_fill = try r.readUleb32() },
                else => return error.UnsupportedOpcode,
            };
        },

        // SIMD (0xFD プリフィックス)
        0xFD => blk: {
            const sub = try r.readUleb32();
            const def = simdDef(sub) orelse return error.UnsupportedOpcode;
            const payload: SimdImmPayload = switch (def.imm) {
                .none => .{ .none = {} },
                .lane => .{ .lane = try r.readByte() },
                .shuffle => shuffle_blk: {
                    var s: [16]u8 = undefined;
                    @memcpy(&s, try r.readBytes(16));
                    break :shuffle_blk .{ .shuffle = s };
                },
                .memarg => .{ .memarg = try readMemArg(r) },
                .memarg_lane => .{ .memarg_lane = .{ .memarg = try readMemArg(r), .lane = try r.readByte() } },
                .const16 => const16_blk: {
                    var c: [16]u8 = undefined;
                    @memcpy(&c, try r.readBytes(16));
                    break :const16_blk .{ .const16 = c };
                },
            };
            break :blk .{ .simd = .{ .op = sub, .imm = payload } };
        },

        else => error.UnsupportedOpcode,
    };
}

const testing = std.testing;

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    instructions: []Instruction,

    fn deinit(self: *Decoded) void {
        self.arena.deinit();
    }
};

fn decodeWith(bytes: []const u8) !Decoded {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const insns = try decode(arena.allocator(), bytes);
    return .{ .arena = arena, .instructions = insns };
}

test "decode i32.const and end" {
    // i32.const 42 ; end
    const code = [_]u8{ 0x41, 0x2A, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 2), insns.len);
    try testing.expectEqual(Instruction{ .i32_const = 42 }, insns[0]);
    try testing.expectEqual(Instruction.end, insns[1]);
}

test "decode block resolves matching end" {
    // block ; i32.const 1 ; end ; end
    const code = [_]u8{ 0x02, 0x40, 0x41, 0x01, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 4), insns.len);
    try testing.expectEqual(BlockType.empty, insns[0].block.block_type);
    try testing.expectEqual(@as(u32, 2), insns[0].block.end);
    try testing.expectEqual(Instruction.end, insns[3]);
}

test "decode block with type index" {
    // block (type 0) ; end ; end — type index 0 は s33 の 0x00。
    const code = [_]u8{ 0x02, 0x00, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 3), insns.len);
    try testing.expectEqual(BlockType{ .type_idx = 0 }, insns[0].block.block_type);
}

test "decode block with multi-byte type index" {
    // block (type 300) ; end ; end — s33 の 300 = 0xAC 0x02。
    const code = [_]u8{ 0x02, 0xAC, 0x02, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(BlockType{ .type_idx = 300 }, d.instructions[0].block.block_type);
}

test "decode block with reference value type" {
    // block (result funcref) ; end ; end — 0x70 は参照型ブロック型。
    const code = [_]u8{ 0x02, 0x70, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(BlockType{ .value = .funcref }, d.instructions[0].block.block_type);
}

test "decode block with externref value type" {
    // block (result externref) ; end ; end — 0x6F は参照型ブロック型。
    const code = [_]u8{ 0x02, 0x6F, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(BlockType{ .value = .externref }, d.instructions[0].block.block_type);
}

test "decode block with v128 value type" {
    // block (result v128) ; end ; end — 0x7B は v128 ブロック型。
    const code = [_]u8{ 0x02, 0x7B, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(BlockType{ .value = .v128 }, d.instructions[0].block.block_type);
}

test "decode rejects negative block type index" {
    // block (type -6) — s33 の -6 = 0x7A。負値は 2.0 コアでは無効。
    const code = [_]u8{ 0x02, 0x7A, 0x0B, 0x0B };
    try testing.expectError(error.UnsupportedBlockType, decodeWith(&code));
}

test "decode if with else resolves both targets" {
    // if ; nop ; else ; nop ; end ; end
    const code = [_]u8{ 0x04, 0x40, 0x01, 0x05, 0x01, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 6), insns.len);
    try testing.expectEqual(@as(?u32, 2), insns[0].if_.else_);
    try testing.expectEqual(@as(u32, 4), insns[0].if_.end);
}

test "decode memory load with memarg" {
    // i32.load align=2 offset=8 ; end
    const code = [_]u8{ 0x28, 0x02, 0x08, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 2), insns.len);
    try testing.expectEqual(@as(u32, 2), insns[0].i32_load.alignment);
    try testing.expectEqual(@as(u64, 8), insns[0].i32_load.offset);
    try testing.expectEqual(@as(u32, 0), insns[0].i32_load.mem_idx);
}

test "decode memory load with explicit memidx" {
    // i32.load align=2 memidx=3 offset=8 — align フィールド bit6=1 (0x42)。
    // 符号化順序は align(0x42) → memidx(0x03) → offset(0x08)。
    const code = [_]u8{ 0x28, 0x42, 0x03, 0x08, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 2), insns.len);
    try testing.expectEqual(@as(u32, 2), insns[0].i32_load.alignment);
    try testing.expectEqual(@as(u64, 8), insns[0].i32_load.offset);
    try testing.expectEqual(@as(u32, 3), insns[0].i32_load.mem_idx);
}

test "decode memory.size and memory.grow with memidx" {
    // memory.size 2 ; memory.grow 1 ; end — memidx は常に u32 LEB。
    const code = [_]u8{ 0x3F, 0x02, 0x40, 0x01, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 3), insns.len);
    try testing.expectEqual(Instruction{ .memory_size = 2 }, insns[0]);
    try testing.expectEqual(Instruction{ .memory_grow = 1 }, insns[1]);
}

test "decode bulk memory ops" {
    // memory.copy (memidx 0,0) ; memory.fill (memidx 0) ; end
    const code = [_]u8{ 0xFC, 0x0A, 0x00, 0x00, 0xFC, 0x0B, 0x00, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 3), insns.len);
    try testing.expectEqual(Instruction{ .memory_copy = .{ .dst = 0, .src = 0 } }, insns[0]);
    try testing.expectEqual(Instruction{ .memory_fill = .{ .mem_idx = 0 } }, insns[1]);
}

test "decode memory.copy retains distinct dst and src memidx" {
    // memory.copy (dst 1, src 2) ; end
    const code = [_]u8{ 0xFC, 0x0A, 0x01, 0x02, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(Instruction{ .memory_copy = .{ .dst = 1, .src = 2 } }, d.instructions[0]);
}

test "decode bulk memory segments and table copy" {
    // memory.init 0 0; data.drop 0; table.init 0 0; elem.drop 0; table.copy 0 1; end
    const code = [_]u8{
        0xFC, 0x08, 0x00, 0x00,
        0xFC, 0x09, 0x00, 0xFC,
        0x0C, 0x00, 0x00, 0xFC,
        0x0D, 0x00, 0xFC, 0x0E,
        0x00, 0x01, 0x0B,
    };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 6), insns.len);
    try testing.expectEqual(Instruction{ .memory_init = .{ .data_idx = 0, .mem_idx = 0 } }, insns[0]);
    try testing.expectEqual(Instruction{ .data_drop = 0 }, insns[1]);
    try testing.expectEqual(Instruction{ .table_init = .{ .elem_idx = 0, .table_idx = 0 } }, insns[2]);
    try testing.expectEqual(Instruction{ .elem_drop = 0 }, insns[3]);
    try testing.expectEqual(Instruction{ .table_copy = .{ .dst = 0, .src = 1 } }, insns[4]);
}

test "decode trunc_sat opcodes" {
    // 0xFC 0x00..0x07 を 8 命令へ正しく対応づける。
    const subops = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07 };
    const expected = [_]Instruction{
        .i32_trunc_sat_f32_s,
        .i32_trunc_sat_f32_u,
        .i32_trunc_sat_f64_s,
        .i32_trunc_sat_f64_u,
        .i64_trunc_sat_f32_s,
        .i64_trunc_sat_f32_u,
        .i64_trunc_sat_f64_s,
        .i64_trunc_sat_f64_u,
    };
    for (subops, expected) |sub, want| {
        const code = [_]u8{ 0xFC, sub, 0x0B };
        var d = try decodeWith(&code);
        defer d.deinit();
        try testing.expectEqual(@as(usize, 2), d.instructions.len);
        try testing.expectEqual(want, d.instructions[0]);
    }
}

test "decode rejects unknown 0xFC subopcode" {
    // 0xFC 0x12 は未定義。UnsupportedOpcode。
    const code = [_]u8{ 0xFC, 0x12, 0x00, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&code));
}

test "decode v128.const" {
    const code = [_]u8{ 0xFD, 0x0C, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x0C), s.op);
    try testing.expectEqualSlices(u8, &[_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, &s.imm.const16);
}

test "decode i8x16.splat has no immediate" {
    const code = [_]u8{ 0xFD, 0x0F, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x0F), s.op);
    try testing.expect(s.imm == .none);
}

test "decode i8x16.extract_lane_s reads lane index" {
    const code = [_]u8{ 0xFD, 0x15, 0x05, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x15), s.op);
    try testing.expectEqual(@as(u8, 5), s.imm.lane);
}

test "decode i8x16.shuffle reads 16-byte mask" {
    const mask = [_]u8{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };
    var code: [19]u8 = undefined;
    code[0] = 0xFD;
    code[1] = 0x0D;
    @memcpy(code[2..18], &mask);
    code[18] = 0x0B;
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x0D), s.op);
    try testing.expectEqualSlices(u8, &mask, &s.imm.shuffle);
}

test "decode rejects unimplemented 0xFD subopcode" {
    // 0xFD 0x9A は未割り当て（reserved）の SIMD サブオペコード。UnsupportedOpcode。
    const code = [_]u8{ 0xFD, 0x9A, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&code));
}

test "decode relaxed SIMD subopcode 0x100+ (ULEB128 2-byte)" {
    // 0x100 = ULEB128 0x80 0x02 → i8x16.relaxed_swizzle（256 制限撤去の検証）。
    const code = [_]u8{ 0xFD, 0x80, 0x02, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x100), s.op);
    try testing.expect(s.imm == .none);
}

test "decode relaxed SIMD subopcode 0x113 (ULEB128 2-byte)" {
    // 0x113 = ULEB128 0x93 0x02 → i32x4.relaxed_dot_i8x16_i7x16_add_s（relaxed 最大値）。
    const code = [_]u8{ 0xFD, 0x93, 0x02, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x113), s.op);
    try testing.expect(s.imm == .none);
}

test "decode rejects 0xFD subopcode beyond simd_table" {
    // 0x114 は relaxed 予約域外の未定義サブオペコード。UnsupportedOpcode。
    const code = [_]u8{ 0xFD, 0x94, 0x02, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&code));
}

test "decode v128.load reads memarg" {
    // 0xFD 0x00 align=4 offset=8 → memarg。
    const code = [_]u8{ 0xFD, 0x00, 0x04, 0x08, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x00), s.op);
    try testing.expectEqual(@as(u32, 4), s.imm.memarg.alignment);
    try testing.expectEqual(@as(u64, 8), s.imm.memarg.offset);
}

test "decode v128.load8_lane reads memarg and lane" {
    // 0xFD 0x54 align=0 offset=0 lane=5 → memarg + lane。
    const code = [_]u8{ 0xFD, 0x54, 0x00, 0x00, 0x05, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const s = d.instructions[0].simd;
    try testing.expectEqual(@as(u32, 0x54), s.op);
    try testing.expectEqual(@as(u32, 0), s.imm.memarg_lane.memarg.alignment);
    try testing.expectEqual(@as(u8, 5), s.imm.memarg_lane.lane);
}

test "decode bulk memory memidx is uleb not byte" {
    // memory.fill の memidx は varuint32。非カノニカルな 0x80 0x00（=0）も正しく読む。
    const code = [_]u8{ 0xFC, 0x0B, 0x80, 0x00, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 2), insns.len);
    try testing.expectEqual(Instruction{ .memory_fill = .{ .mem_idx = 0 } }, insns[0]);
}

test "decode br_table" {
    // br_table [0,1] default 2 ; end
    const code = [_]u8{ 0x0E, 0x02, 0x00, 0x01, 0x02, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 2), insns.len);
    try testing.expectEqual(@as(usize, 2), insns[0].br_table.labels.len);
    try testing.expectEqual(@as(u32, 0), insns[0].br_table.labels[0]);
    try testing.expectEqual(@as(u32, 1), insns[0].br_table.labels[1]);
    try testing.expectEqual(@as(u32, 2), insns[0].br_table.default);
}

test "decode rejects unknown opcode" {
    const code = [_]u8{ 0x06, 0x0B }; // 0x06 = try (例外処理, 未対応)
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&code));
}

test "decode table.get and table.set" {
    const code = [_]u8{ 0x25, 0x00, 0x26, 0x00, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 3), insns.len);
    try testing.expectEqual(Instruction{ .table_get = 0 }, insns[0]);
    try testing.expectEqual(Instruction{ .table_set = 0 }, insns[1]);
}

test "decode reference ops" {
    // ref.null funcref ; ref.is_null ; ref.func 0 ; end
    const code = [_]u8{ 0xD0, 0x70, 0xD1, 0xD2, 0x00, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 4), insns.len);
    try testing.expectEqual(Instruction{ .ref_null = .func }, insns[0]);
    try testing.expectEqual(Instruction.ref_is_null, insns[1]);
    try testing.expectEqual(Instruction{ .ref_func = 0 }, insns[2]);
}

test "decode ref.null externref" {
    const code = [_]u8{ 0xD0, 0x6F, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(Instruction{ .ref_null = .extern_ }, d.instructions[0]);
}

test "decode ref.null typed heap types" {
    // ref.null (type 5) ; ref.null exn ; end
    const code = [_]u8{ 0xD0, 0x05, 0xD0, 0x69, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(@as(usize, 3), d.instructions.len);
    try testing.expectEqual(Instruction{ .ref_null = .{ .type_idx = 5 } }, d.instructions[0]);
    try testing.expectEqual(Instruction{ .ref_null = .exn }, d.instructions[1]);
}

test "decode block with typed reference block types" {
    // block (result (ref null 3)) ; block (result (ref extern)) ; end ; end ; end
    const code = [_]u8{ 0x02, 0x63, 0x03, 0x02, 0x64, 0x6F, 0x0B, 0x0B, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const null_idx3 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 3 } } };
    const non_null_extern = ValType{ .ref = .{ .nullable = false, .heap_type = .extern_ } };
    try testing.expectEqual(BlockType{ .value = null_idx3 }, d.instructions[0].block.block_type);
    try testing.expectEqual(BlockType{ .value = non_null_extern }, d.instructions[1].block.block_type);
}

test "decode select_t with typed reference" {
    // select (result (ref null func)) ; end
    const code = [_]u8{ 0x1C, 0x01, 0x63, 0x70, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(Instruction{ .select_t = ValType.funcref }, d.instructions[0]);
}

test "decode typed select" {
    // select (result i32) ; end — 0x1C 0x01 0x7F
    const code = [_]u8{ 0x1C, 0x01, 0x7F, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    try testing.expectEqual(Instruction{ .select_t = .i32 }, d.instructions[0]);
}

test "decode return_call and return_call_indirect" {
    // return_call 3 ; return_call_indirect 1 2 ; end
    const code = [_]u8{ 0x12, 0x03, 0x13, 0x01, 0x02, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 3), insns.len);
    try testing.expectEqual(Instruction{ .return_call = 3 }, insns[0]);
    try testing.expectEqual(Instruction{ .return_call_indirect = .{ .type_idx = 1, .table_idx = 2 } }, insns[1]);
}

test "decode table bulk ops" {
    // table.grow 0 ; table.size 0 ; table.fill 0 ; end
    const code = [_]u8{ 0xFC, 0x0F, 0x00, 0xFC, 0x10, 0x00, 0xFC, 0x11, 0x00, 0x0B };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 4), insns.len);
    try testing.expectEqual(Instruction{ .table_grow = 0 }, insns[0]);
    try testing.expectEqual(Instruction{ .table_size = 0 }, insns[1]);
    try testing.expectEqual(Instruction{ .table_fill = 0 }, insns[2]);
}

test "decode rejects unterminated block" {
    // block (end なし)
    const code = [_]u8{ 0x02, 0x40, 0x41, 0x00 };
    try testing.expectError(error.UnterminatedBlock, decodeWith(&code));
}

test "decode rejects stray else" {
    const code = [_]u8{ 0x05, 0x0B };
    try testing.expectError(error.UnexpectedElse, decodeWith(&code));
}

test "decode function reference instructions" {
    // call_ref 3 ; return_call_ref 4 ; ref.eq ; ref.as_non_null ;
    // br_on_null 2 ; br_on_non_null 5 ; end
    const code = [_]u8{
        0x14, 0x03,
        0x15, 0x04,
        0xD3, 0xD4,
        0xD5, 0x02,
        0xD6, 0x05,
        0x0B,
    };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(@as(usize, 7), insns.len);
    try testing.expectEqual(Instruction{ .call_ref = 3 }, insns[0]);
    try testing.expectEqual(Instruction{ .return_call_ref = 4 }, insns[1]);
    try testing.expectEqual(Instruction.ref_eq, insns[2]);
    try testing.expectEqual(Instruction.ref_as_non_null, insns[3]);
    try testing.expectEqual(Instruction{ .br_on_null = 2 }, insns[4]);
    try testing.expectEqual(Instruction{ .br_on_non_null = 5 }, insns[5]);
    try testing.expectEqual(Instruction.end, insns[6]);
}

test "decode GC instructions" {
    const code = [_]u8{
        0xFB, 0x00, 0x01, // struct.new 1
        0xFB, 0x01, 0x01, // struct.new_default 1
        0xFB, 0x02, 0x01, 0x02, // struct.get 1 2
        0xFB, 0x03, 0x01, 0x02, // struct.get_s 1 2
        0xFB, 0x04, 0x01, 0x02, // struct.get_u 1 2
        0xFB, 0x05, 0x01, 0x02, // struct.set 1 2
        0xFB, 0x06, 0x01, // array.new 1
        0xFB, 0x07, 0x01, // array.new_default 1
        0xFB, 0x08, 0x01, 0x03, // array.new_fixed 1 3
        0xFB, 0x0B, 0x01, // array.get 1
        0xFB, 0x0C, 0x01, // array.get_s 1
        0xFB, 0x0D, 0x01, // array.get_u 1
        0xFB, 0x0E, 0x01, // array.set 1
        0xFB, 0x0F, // array.len
        0xFB, 0x10, 0x01, // array.fill 1
        0xFB, 0x11, 0x01, 0x02, // array.copy 1 2
        0xFB, 0x14, 0x6B, // ref.test struct
        0xFB, 0x15, 0x6C, // ref.test_null i31
        0xFB, 0x16, 0x01, // ref.cast 1
        0xFB, 0x17, 0x6E, // ref.cast_null any
        0xFB, 0x18, 0x02, 0x01, 0x6B, 0x01, // br_on_cast castop=2 label=1 struct -> 1
        0xFB, 0x19, 0x00, 0x02, 0x01, 0x02, // br_on_cast_fail castop=0 label=2 1 -> 2
        0xFB, 0x1A, // any.convert_extern
        0xFB, 0x1B, // extern.convert_any
        0xFB, 0x1C, // ref.i31
        0xFB, 0x1D, // i31.get_s
        0xFB, 0x1E, // i31.get_u
        0x0B,
    };
    var d = try decodeWith(&code);
    defer d.deinit();
    const insns = d.instructions;
    try testing.expectEqual(Instruction{ .struct_new = 1 }, insns[0]);
    try testing.expectEqual(Instruction{ .struct_new_default = 1 }, insns[1]);
    try testing.expectEqual(Instruction{ .struct_get = .{ .type_idx = 1, .field_idx = 2 } }, insns[2]);
    try testing.expectEqual(Instruction{ .array_new_fixed = .{ .type_idx = 1, .count = 3 } }, insns[8]);
    try testing.expectEqual(Instruction.array_len, insns[13]);
    try testing.expectEqual(Instruction{ .array_copy = .{ .dst_type_idx = 1, .src_type_idx = 2 } }, insns[15]);
    try testing.expectEqual(Instruction{ .ref_test = .struct_ }, insns[16]);
    try testing.expectEqual(Instruction{ .ref_test_null = .i31 }, insns[17]);
    try testing.expectEqual(Instruction{ .ref_cast = .{ .type_idx = 1 } }, insns[18]);
    try testing.expectEqual(Instruction{ .ref_cast_null = .any }, insns[19]);
    try testing.expectEqual(Instruction{ .br_on_cast = .{
        .label = 1,
        .src_nullable = false,
        .dst_nullable = true,
        .src_heap = .struct_,
        .dst_heap = .{ .type_idx = 1 },
    } }, insns[20]);
    try testing.expectEqual(Instruction{ .br_on_cast_fail = .{
        .label = 2,
        .src_nullable = false,
        .dst_nullable = false,
        .src_heap = .{ .type_idx = 1 },
        .dst_heap = .{ .type_idx = 2 },
    } }, insns[21]);
    try testing.expectEqual(Instruction.any_convert_extern, insns[22]);
    try testing.expectEqual(Instruction.extern_convert_any, insns[23]);
    try testing.expectEqual(Instruction.ref_i31, insns[24]);
    try testing.expectEqual(Instruction.i31_get_s, insns[25]);
    try testing.expectEqual(Instruction.i31_get_u, insns[26]);
    try testing.expectEqual(Instruction.end, insns[27]);
}

test "decode GC rejects out-of-scope subopcodes and castop" {
    const data_bad = [_]u8{ 0xFB, 0x09, 0x01, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&data_bad));
    const init_bad = [_]u8{ 0xFB, 0x12, 0x01, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&init_bad));
    const cast_bad = [_]u8{ 0xFB, 0x18, 0x04, 0x00, 0x6B, 0x6B, 0x0B };
    try testing.expectError(error.UnsupportedOpcode, decodeWith(&cast_bad));
}

//! C の関数の呼び出し（FFI 設計 §3.2）。型から置き場所を決める部分は
//! 実行している OS に依存しない。スタックの位置は引数領域の先頭から数える。

const std = @import("std");
const builtin = @import("builtin");

pub const Kind = enum {
    i8_,
    u8_,
    i16_,
    u16_,
    i32_,
    u32_,
    i64_,
    u64_,
    float,
    double,
    void_,

    pub fn size(k: Kind) usize {
        return switch (k) {
            .i8_, .u8_ => 1,
            .i16_, .u16_ => 2,
            .i32_, .u32_, .float => 4,
            .i64_, .u64_, .double => 8,
            .void_ => unreachable,
        };
    }

    fn floating(k: Kind) bool {
        return k == .float or k == .double;
    }
};

const Abi = enum { win64, sysv, aapcs64, darwin };
const Location = union(enum) { integer: usize, fp: usize, stack: usize };
const Layout = struct {
    locations: [16]Location = undefined,
    stack_bytes: usize = 0,
    // Windows で先頭の 4 個のうち浮動小数の位置にビットを立てる。
    fp_mask: u4 = 0,

    fn spill(l: *Layout, width: usize) Location {
        const offset = std.mem.alignForward(usize, l.stack_bytes, width);
        l.stack_bytes = offset + width;
        return .{ .stack = offset };
    }
};

fn layoutWindows(kinds: []const Kind) Layout {
    var l: Layout = .{};
    for (kinds, 0..) |k, i| {
        if (i >= 4) {
            l.locations[i] = l.spill(8);
        } else if (k.floating()) {
            l.fp_mask |= @as(u4, 1) << @intCast(i);
            l.locations[i] = .{ .fp = i };
        } else {
            l.locations[i] = .{ .integer = i };
        }
    }
    return l;
}

fn layoutIndependent(kinds: []const Kind, comptime int_limit: usize, comptime darwin: bool) Layout {
    var l: Layout = .{};
    var ints: usize = 0;
    var fps: usize = 0;
    for (kinds, 0..) |k, i| {
        if (k.floating() and fps < 8) {
            l.locations[i] = .{ .fp = fps };
            fps += 1;
        } else if (!k.floating() and ints < int_limit) {
            l.locations[i] = .{ .integer = ints };
            ints += 1;
        } else {
            l.locations[i] = l.spill(if (darwin) k.size() else 8);
        }
    }
    if (darwin) l.stack_bytes = std.mem.alignForward(usize, l.stack_bytes, 16);
    return l;
}

fn layout(comptime abi: Abi, kinds: []const Kind) Layout {
    return switch (abi) {
        .win64 => layoutWindows(kinds),
        .sysv => layoutIndependent(kinds, 6, false),
        .aapcs64 => layoutIndependent(kinds, 8, false),
        .darwin => layoutIndependent(kinds, 8, true),
    };
}

const Frame = struct {
    integer: [8]u64 = @splat(0),
    fp: [8]u64 = @splat(0),
    stack: [16]u64 = @splat(0),
};

pub const Result = struct { bits: u64, err: u32 };

const native: Abi = switch (builtin.os.tag) {
    .windows => .win64,
    .macos => if (builtin.cpu.arch == .aarch64) .darwin else .sysv,
    else => if (builtin.cpu.arch == .aarch64) .aapcs64 else .sysv,
};

/// 整数は 64 ビットまで拡張済み。float は下位 32 ビットに入っている。
/// 整数の戻り値は上位が不定なので、呼び出し元で宣言の幅に切り詰める。
pub fn call(address: usize, kinds: []const Kind, args: []const u64, result: Kind) Result {
    if (builtin.os.tag == .linux and !builtin.link_libc) unreachable;
    const l = layout(native, kinds);
    var frame: Frame = .{};
    for (kinds, args, 0..) |k, value, i| {
        switch (l.locations[i]) {
            .integer => |n| frame.integer[n] = value,
            .fp => |n| frame.fp[n] = value,
            .stack => |offset| {
                // 対象はいずれもリトルエンディアン。macOS は下位の必要なバイトだけ詰める。
                const width = if (native == .darwin) k.size() else 8;
                @memcpy(std.mem.asBytes(&frame.stack)[offset..][0..width], std.mem.asBytes(&value)[0..width]);
            },
        }
    }
    if (native == .win64) {
        switch (l.fp_mask) {
            inline else => |mask| return dispatch(mask, address, &frame, l.stack_bytes, result),
        }
    }
    return dispatch(0, address, &frame, l.stack_bytes, result);
}

fn dispatch(comptime mask: u4, address: usize, frame: *const Frame, bytes: usize, result: Kind) Result {
    return switch (bytes) {
        0 => invoke(mask, 0, address, frame, result),
        1...32 => invoke(mask, 4, address, frame, result),
        else => invoke(mask, 16, address, frame, result),
    };
}

// レジスタを使い切ってから u64 を並べると、残りはすべてスタックに置かれる。
// Windows は先頭の 4 個の型を位置ごとに決める。ほかは整数の次に浮動小数を並べる。
fn invoke(comptime mask: u4, comptime slots: usize, address: usize, frame: *const Frame, result: Kind) Result {
    const ints = if (native == .sysv) 6 else 8;
    const regs = if (native == .win64) 4 else ints + 8;
    const types = comptime blk: {
        var t: [regs + slots]type = @splat(u64);
        for (0..regs) |i| {
            const fp = if (native == .win64) mask & (@as(u4, 1) << @intCast(i)) != 0 else i >= ints;
            if (fp) t[i] = f64;
        }
        break :blk t;
    };
    var args: @Tuple(&types) = undefined;
    inline for (types, 0..) |T, i| {
        if (i >= regs) {
            args[i] = frame.stack[i - regs];
        } else if (T == f64) {
            args[i] = @bitCast(frame.fp[if (native == .win64) i else i - ints]);
        } else {
            args[i] = frame.integer[i];
        }
    }
    return switch (result) {
        .void_ => invokeTyped(void, &types, address, args),
        .float => invokeTyped(f32, &types, address, args),
        .double => invokeTyped(f64, &types, address, args),
        else => invokeTyped(u64, &types, address, args),
    };
}

inline fn invokeTyped(comptime R: type, comptime types: []const type, address: usize, args: anytype) Result {
    const F = @Fn(types, &@as([types.len]std.lang.Type.Fn.ParamAttributes, @splat(.{})), R, .{ .@"callconv" = .c });
    const f: *const F = @ptrFromInt(address);
    // errno の場所は呼び出し前に取得し、戻った直後は読み取るだけにする。
    const windows = builtin.os.tag == .windows;
    const errno = if (!windows) std.c._errno() else {};
    const value = @call(.auto, f, args);
    const err: u32 = if (windows) @backingInt(std.os.windows.GetLastError()) else @bitCast(errno.*);
    const bits: u64 = switch (R) {
        void => 0,
        f32 => @as(u32, @bitCast(value)),
        else => @bitCast(value),
    };
    return .{ .bits = bits, .err = err };
}

fn testMixed(a: i32, b: f64, c: f32, d: i16, e: i32) callconv(.c) f64 {
    return @as(f64, @floatFromInt(a + d + e)) + b + c;
}

test "C の関数に整数と浮動小数を混ぜて渡す" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest;
    const r = call(@intFromPtr(&testMixed), &.{ .i32_, .double, .float, .i16_, .i32_ }, &.{ 1, @bitCast(@as(f64, 0.25)), @as(u32, @bitCast(@as(f32, 0.5))), 2, 3 }, .double);
    try std.testing.expectEqual(@as(f64, 6.75), @as(f64, @bitCast(r.bits)));
}

fn expectLocations(l: Layout, expected: []const Location, bytes: usize) !void {
    try std.testing.expectEqual(bytes, l.stack_bytes);
    for (expected, 0..) |loc, i| try std.testing.expectEqualDeep(loc, l.locations[i]);
}

test "Windows x86-64 は値の種類によらず先頭 4 個の位置を使う" {
    const l = layout(.win64, &.{ .double, .i16_, .float, .i64_, .i8_, .float, .u16_ });
    try std.testing.expectEqual(@as(u4, 0b0101), l.fp_mask);
    try expectLocations(l, &.{
        .{ .fp = 0 },    .{ .integer = 1 }, .{ .fp = 2 },     .{ .integer = 3 },
        .{ .stack = 0 }, .{ .stack = 8 },   .{ .stack = 16 },
    }, 24);
}

const mixed = [_]Kind{
    .i8_, .float, .i16_, .i32_, .double, .i64_, .i32_, .i64_,
    .u8_, .float, .u32_, .i8_,  .i16_,   .u32_, .i8_,  .u64_,
};

test "SysV は 7 個目の整数をスタックに置き、その次の float はレジスタに置く" {
    try expectLocations(layout(.sysv, &mixed), &.{
        .{ .integer = 0 }, .{ .fp = 0 },      .{ .integer = 1 }, .{ .integer = 2 },
        .{ .fp = 1 },      .{ .integer = 3 }, .{ .integer = 4 }, .{ .integer = 5 },
        .{ .stack = 0 },   .{ .fp = 2 },      .{ .stack = 8 },   .{ .stack = 16 },
        .{ .stack = 24 },  .{ .stack = 32 },  .{ .stack = 40 },  .{ .stack = 48 },
    }, 56);
}

test "AAPCS64 は 9 個目の整数から 8 バイトずつ使う" {
    try expectLocations(layout(.aapcs64, &mixed), &.{
        .{ .integer = 0 }, .{ .fp = 0 },      .{ .integer = 1 }, .{ .integer = 2 },
        .{ .fp = 1 },      .{ .integer = 3 }, .{ .integer = 4 }, .{ .integer = 5 },
        .{ .integer = 6 }, .{ .fp = 2 },      .{ .integer = 7 }, .{ .stack = 0 },
        .{ .stack = 8 },   .{ .stack = 16 },  .{ .stack = 24 },  .{ .stack = 32 },
    }, 40);
}

test "macOS AArch64 はスタックの値を型の境界に、全体を 16 バイトにそろえる" {
    try expectLocations(layout(.darwin, &mixed), &.{
        .{ .integer = 0 }, .{ .fp = 0 },      .{ .integer = 1 }, .{ .integer = 2 },
        .{ .fp = 1 },      .{ .integer = 3 }, .{ .integer = 4 }, .{ .integer = 5 },
        .{ .integer = 6 }, .{ .fp = 2 },      .{ .integer = 7 }, .{ .stack = 0 },
        .{ .stack = 2 },   .{ .stack = 4 },   .{ .stack = 8 },   .{ .stack = 16 },
    }, 32);
}

test "独立のレジスタを使う ABI では 9 個目の浮動小数からスタックに置く" {
    const kinds = [_]Kind{
        .double, .float, .float, .double, .double, .double, .float, .float,
        .float,  .i8_,   .float, .double,
    };
    inline for (.{ Abi.sysv, Abi.aapcs64, Abi.darwin }) |abi| {
        try expectLocations(layout(abi, &kinds), &.{
            .{ .fp = 0 },    .{ .fp = 1 },      .{ .fp = 2 },                               .{ .fp = 3 },
            .{ .fp = 4 },    .{ .fp = 5 },      .{ .fp = 6 },                               .{ .fp = 7 },
            .{ .stack = 0 }, .{ .integer = 0 }, .{ .stack = if (abi == .darwin) 4 else 8 }, .{ .stack = if (abi == .darwin) 8 else 16 },
        }, if (abi == .darwin) 16 else 24);
    }
}

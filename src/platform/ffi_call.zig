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

// コールバック（FFI 設計 §3.3）。入口のコードは全枠とも実行ファイルに含める。
// 枠番号だけを引数に使わないレジスタで渡し、ヒープの表を読むのは
// dispatchCallback が TLS とスタックを検査してからにする。
pub const callback_count = 64;

pub const CallbackFrame = extern struct {
    integer: [8]u64,
    fp: [8]u64,
    stack: [*]const u8,

    comptime {
        // 入口のアセンブリが使うバイト位置。
        std.debug.assert(@offsetOf(CallbackFrame, "fp") == 64);
        std.debug.assert(@offsetOf(CallbackFrame, "stack") == 128);
        std.debug.assert(@sizeOf(CallbackFrame) == 136);
    }

    pub fn decode(frame: *const CallbackFrame, kinds: []const Kind, out: []u64) void {
        std.debug.assert(kinds.len <= 8);
        frame.decodeFor(native, kinds, out);
    }

    fn decodeFor(frame: *const CallbackFrame, comptime abi: Abi, kinds: []const Kind, out: []u64) void {
        const l = layout(abi, kinds);
        for (kinds, out[0..kinds.len], 0..) |k, *dest, i| {
            const bits = switch (l.locations[i]) {
                .integer => |n| frame.integer[n],
                .fp => |n| frame.fp[n],
                .stack => |offset| blk: {
                    // macOS では次の引数が隣接し得る。上位バイトは読まない。
                    const width = k.size();
                    var v: u64 = 0;
                    @memcpy(std.mem.asBytes(&v)[0..width], frame.stack[offset..][0..width]);
                    break :blk v;
                },
            };
            dest.* = switch (k) {
                inline .i8_, .i16_, .i32_ => |tag| blk: {
                    const T = @Int(.signed, tag.size() * 8);
                    const x: T = @truncate(@as(i64, @bitCast(bits)));
                    break :blk @bitCast(@as(i64, x));
                },
                .u8_ => @as(u8, @truncate(bits)),
                .u16_ => @as(u16, @truncate(bits)),
                .u32_, .float => @as(u32, @truncate(bits)),
                .u64_, .i64_, .double => bits,
                .void_ => unreachable,
            };
        }
    }
};

const Callback = *const fn (usize, *const CallbackFrame) callconv(.c) u64;
const Entry = *const fn () callconv(.naked) void;

pub fn callbackAddress(comptime dispatchCallback: Callback, index: usize) usize {
    if (builtin.os.tag == .linux and !builtin.link_libc) unreachable;
    const entries = comptime blk: {
        @setEvalBranchQuota(10000);
        var table: [callback_count]Entry = undefined;
        for (0..callback_count) |i| table[i] = callbackEntry(dispatchCallback, i);
        break :blk table;
    };
    return @intFromPtr(entries[index]);
}

fn callbackEntry(comptime dispatchCallback: Callback, comptime index: usize) Entry {
    return &struct {
        fn entry() callconv(.naked) void {
            const id = std.fmt.comptimePrint("{d}", .{index});
            if (native == .win64 or native == .sysv) {
                asm volatile ("movl $" ++ id ++ ", %%r10d\njmp %[common:P]"
                    :
                    : [common] "i" (comptime callbackCommon(dispatchCallback)),
                );
            } else {
                asm volatile ("mov x9, #" ++ id ++ "\nb %[common]"
                    :
                    : [common] "i" (comptime callbackCommon(dispatchCallback)),
                );
            }
        }
    }.entry;
}

// callee-saved レジスタにある Lisp の値も GC がスタックから拾えるようにする。
// これらのレジスタは C の呼び出し規約で保持されるので、書き戻しは不要。
// 戻り値は同じビット列を整数と浮動小数の両方のレジスタに置く。
// float は下位 32 ビット、void はどちらも読まない。
fn callbackCommon(comptime dispatchCallback: Callback) Entry {
    return &struct {
        fn common() callconv(.naked) void {
            switch (native) {
                .win64, .sysv => {
                    // rsp+0〜31 は Windows の shadow space、+32 から CallbackFrame。
                    // スタックの引数は元の rsp + 戻り先の 8 バイト（Windows はさらに 32）。
                    const head = if (native == .win64)
                        \\subq $392, %%rsp
                        \\movq %%rcx, 32(%%rsp)
                        \\movq %%rdx, 40(%%rsp)
                        \\movq %%r8, 48(%%rsp)
                        \\movq %%r9, 56(%%rsp)
                        \\leaq 432(%%rsp), %%rax
                        \\movq %%rsi, 216(%%rsp)
                        \\movq %%rdi, 224(%%rsp)
                        \\movdqu %%xmm6, 232(%%rsp)
                        \\movdqu %%xmm7, 248(%%rsp)
                        \\movdqu %%xmm8, 264(%%rsp)
                        \\movdqu %%xmm9, 280(%%rsp)
                        \\movdqu %%xmm10, 296(%%rsp)
                        \\movdqu %%xmm11, 312(%%rsp)
                        \\movdqu %%xmm12, 328(%%rsp)
                        \\movdqu %%xmm13, 344(%%rsp)
                        \\movdqu %%xmm14, 360(%%rsp)
                        \\movdqu %%xmm15, 376(%%rsp)
                    else
                        \\subq $216, %%rsp
                        \\movq %%rdi, 32(%%rsp)
                        \\movq %%rsi, 40(%%rsp)
                        \\movq %%rdx, 48(%%rsp)
                        \\movq %%rcx, 56(%%rsp)
                        \\movq %%r8, 64(%%rsp)
                        \\movq %%r9, 72(%%rsp)
                        \\movq %%xmm4, 128(%%rsp)
                        \\movq %%xmm5, 136(%%rsp)
                        \\movq %%xmm6, 144(%%rsp)
                        \\movq %%xmm7, 152(%%rsp)
                        \\leaq 224(%%rsp), %%rax
                    ;
                    const save =
                        \\movq %%xmm0, 96(%%rsp)
                        \\movq %%xmm1, 104(%%rsp)
                        \\movq %%xmm2, 112(%%rsp)
                        \\movq %%xmm3, 120(%%rsp)
                        \\movq %%rax, 160(%%rsp)
                        \\movq %%rbx, 168(%%rsp)
                        \\movq %%rbp, 176(%%rsp)
                        \\movq %%r12, 184(%%rsp)
                        \\movq %%r13, 192(%%rsp)
                        \\movq %%r14, 200(%%rsp)
                        \\movq %%r15, 208(%%rsp)
                    ;
                    const invokeCallback = if (native == .win64)
                        \\movq %%r10, %%rcx
                        \\leaq 32(%%rsp), %%rdx
                        \\callq %[f:P]
                        \\movq %%rax, %%xmm0
                        \\addq $392, %%rsp
                    else
                        \\movq %%r10, %%rdi
                        \\leaq 32(%%rsp), %%rsi
                        \\callq %[f:P]
                        \\movq %%rax, %%xmm0
                        \\addq $216, %%rsp
                    ;
                    asm volatile (head ++ "\n" ++ save ++ "\n" ++ invokeCallback ++ "\nretq"
                        :
                        : [f] "i" (dispatchCallback),
                    );
                },
                .aapcs64, .darwin => {
                    // sp から CallbackFrame、+144 から保存レジスタ、末尾にフレームレコード。
                    asm volatile (
                        \\sub sp, sp, #304
                        \\stp x0, x1, [sp]
                        \\stp x2, x3, [sp, #16]
                        \\stp x4, x5, [sp, #32]
                        \\stp x6, x7, [sp, #48]
                        \\stp d0, d1, [sp, #64]
                        \\stp d2, d3, [sp, #80]
                        \\stp d4, d5, [sp, #96]
                        \\stp d6, d7, [sp, #112]
                        \\add x10, sp, #304
                        \\str x10, [sp, #128]
                        \\stp x19, x20, [sp, #144]
                        \\stp x21, x22, [sp, #160]
                        \\stp x23, x24, [sp, #176]
                        \\stp x25, x26, [sp, #192]
                        \\stp x27, x28, [sp, #208]
                        \\stp d8, d9, [sp, #224]
                        \\stp d10, d11, [sp, #240]
                        \\stp d12, d13, [sp, #256]
                        \\stp d14, d15, [sp, #272]
                        \\stp x29, x30, [sp, #288]
                        \\add x29, sp, #288
                        \\mov x0, x9
                        \\mov x1, sp
                        \\bl %[f]
                        \\fmov d0, x0
                        \\ldp x29, x30, [sp, #288]
                        \\add sp, sp, #304
                        \\ret
                        :
                        : [f] "i" (dispatchCallback),
                    );
                },
            }
        }
    }.common;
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

test "コールバックの全枠で引数 8 個と枠番号を渡し、狭い整数の符号を広げる" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest;
    const Check = struct {
        fn receive(index: usize, frame: *const CallbackFrame) callconv(.c) u64 {
            var out: [8]u64 = undefined;
            frame.decode(&.{ .i8_, .u8_, .i16_, .u16_, .i32_, .u32_, .i64_, .i8_ }, &out);
            const expected = [_]i64{ -1, 255, -32768, 65535, -2147483648, 4294967295, -7, -8 };
            for (out, expected) |bits, value| if (@as(i64, @bitCast(bits)) != value) return 0;
            return index + 100;
        }
    };
    const F = *const fn (i8, u8, i16, u16, i32, u32, i64, i8) callconv(.c) usize;
    for (0..callback_count) |i| {
        const f: F = @ptrFromInt(callbackAddress(Check.receive, i));
        try std.testing.expectEqual(i + 100, f(-1, 255, -32768, 65535, -2147483648, 4294967295, -7, -8));
    }
}

test "コールバックで浮動小数と整数を混ぜて float と double を返す" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest;
    const Check = struct {
        fn receive(index: usize, frame: *const CallbackFrame) callconv(.c) u64 {
            var out: [8]u64 = undefined;
            frame.decode(&.{ .float, .i8_, .double, .float, .double, .i32_, .float, .double }, &out);
            const expected = [_]u64{ 0x3f800000, @bitCast(@as(i64, -3)), @bitCast(@as(f64, 4.25)), 0x40000000, @bitCast(@as(f64, 0.5)), 7, 0x40400000, @bitCast(@as(f64, 8)) };
            if (!std.mem.eql(u64, &out, &expected)) return 0;
            return if (index == 0) @as(u32, @bitCast(@as(f32, -1.25))) else @bitCast(@as(f64, 0.125));
        }
    };
    inline for (.{ f32, f64 }, 0..) |R, i| {
        const F = *const fn (f32, i8, f64, f32, f64, i32, f32, f64) callconv(.c) R;
        const f: F = @ptrFromInt(callbackAddress(Check.receive, i));
        try std.testing.expectEqual(@as(R, if (i == 0) -1.25 else 0.125), f(1, -3, 4.25, 2, 0.5, 7, 3, 8));
    }
}

test "コールバックの整数と浮動小数を ABI ごとに読み、上位の余分なビットを捨てる" {
    const stack = [_]u64{ 0xaaaa0005, 0xbbbb0006, 0xcccc0007, 0xdddd0008 };
    var frame: CallbackFrame = .{
        .integer = .{ 0x10001, 0x20002, 0x30003, 0x40004, 5, 6, 7, 8 },
        .fp = .{ 0x123400000001, 0x567800000002, 3, 4, 5, 6, 7, 8 },
        .stack = undefined,
    };
    const kinds = [_]Kind{ .i16_, .u16_, .i16_, .i16_, .i16_, .u16_, .i16_, .i16_ };
    var out: [8]u64 = undefined;
    inline for (.{ Abi.win64, Abi.sysv, Abi.aapcs64, Abi.darwin }) |abi| {
        const first = if (abi == .sysv) 2 else 0;
        frame.stack = std.mem.sliceAsBytes(stack[first..]).ptr;
        frame.decodeFor(abi, &kinds, &out);
        try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &out);
        frame.decodeFor(abi, &.{ .u8_, .float, .i8_, .double }, &out);
        if (abi == .win64) {
            try std.testing.expectEqualSlices(u64, &.{ 1, 2, 3, 4 }, out[0..4]);
        } else {
            try std.testing.expectEqualSlices(u64, &.{ 1, 1, 2, 0x567800000002 }, out[0..4]);
        }
    }
}

test "macOS の詰めたスタックから型の幅だけを読む" {
    // 8 引数では AArch64 のレジスタに収まるため、9 個目以降も与えて位置を確かめる。
    const data = [_]u8{ 0xff, 0x77, 0xfe, 0xff, 0x12, 0x34, 0x56, 0x78, 0x80 };
    const frame: CallbackFrame = .{ .integer = @splat(0), .fp = @splat(0), .stack = &data };
    var out: [12]u64 = undefined;
    frame.decodeFor(.darwin, &.{ .u64_, .u64_, .u64_, .u64_, .u64_, .u64_, .u64_, .u64_, .i8_, .i16_, .u32_, .u8_ }, &out);
    try std.testing.expectEqualSlices(u64, &.{ @bitCast(@as(i64, -1)), @bitCast(@as(i64, -2)), 0x78563412, 0x80 }, out[8..]);
}

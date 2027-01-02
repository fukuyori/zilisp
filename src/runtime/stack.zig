//! 下向きに伸びる OS スタック。内部印字や生成コードでも同じ境界を使う。
const std = @import("std");

pub const stack_size = 64 * 1024 * 1024;
const stack_margin = 1024 * 1024;

// Runtime を作る前や境界を取得できなかったときは 0（検査しない）。
threadlocal var limit: usize = 0;

/// コールバックの入口では、溢れたスタックと別のスタックを区別する。
pub fn lowerBound() usize {
    return limit -| stack_margin;
}

pub inline fn stackOk() bool {
    return @frameAddress() > limit;
}

// Thread は初期化時にこの値を写す。Thread のない印字経路だけが検査時に TLS を読む。
pub fn init() usize {
    if (limit == 0) limit = (bottom() orelse return 0) + stack_margin;
    return limit;
}

fn bottom() ?usize {
    switch (@import("builtin").os.tag) {
        .windows => {
            // StackLimit はコミット済みの範囲。現在のフレームを含む予約全体の先頭を使う。
            var info: MemoryBasicInformation = undefined;
            if (VirtualQuery(@ptrFromInt(@frameAddress()), &info, @sizeOf(MemoryBasicInformation)) == 0) return null;
            return info.allocation_base;
        },
        .linux => {
            const mapping = linuxMapping() orelse return null;
            const linux = std.os.linux;
            // ワーカースレッドのスタックはメインと違い、自動拡張されない。
            const reserved = if (linux.gettid() == linux.getpid()) linuxStackSize() else mapping.hi - mapping.lo;
            return linuxBottom(mapping.hi, reserved);
        },
        .macos => {
            const self = std.c.pthread_self();
            // 実機では -stack_size で 64 MiB を指定すると、RLIMIT_STACK が 1 MiB でも
            // pthread_get_stacksize_np は 64 MiB を返し、実際に 65400 KiB まで使えた。
            return @intFromPtr(pthread_get_stackaddr_np(self)) - pthread_get_stacksize_np(self);
        },
        else => return null,
    }
}

// std/start.zig の expandStackSize と同じプログラムヘッダーを読む。
// setrlimit で要求した量を確保できたとは限らないので、現在の soft limit でも制限する。
fn linuxStackSize() usize {
    // libc 経由で起動すると std.os.linux.elf_aux_maybe は設定されない。
    const getauxval = std.posix.system.getauxval;
    const addr = getauxval(std.elf.AT.PHDR);
    if (addr != 0) {
        const headers: [*]const std.elf.ElfN.Phdr = @ptrFromInt(addr);
        for (headers[0..getauxval(std.elf.AT.PHNUM)]) |ph| {
            if (ph.type == std.elf.PT.GNU_STACK and ph.memsz != 0) return @intCast(ph.memsz);
        }
    }
    return stack_size;
}

fn linuxBottom(top: usize, reserved: usize) ?usize {
    const limits = std.posix.getrlimit(.STACK) catch return null;
    return top -| @as(usize, @intCast(@min(reserved, limits.cur)));
}

const MemoryBasicInformation = extern struct {
    base: usize,
    allocation_base: usize,
    allocation_protect: u32,
    region_size: usize,
    state: u32,
    protect: u32,
    kind: u32,
};
extern "kernel32" fn VirtualQuery(address: *const anyopaque, info: *MemoryBasicInformation, len: usize) callconv(.winapi) usize;
extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;

pub extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) *anyopaque;

const Mapping = struct { lo: usize, hi: usize };
threadlocal var linux_mapping: ?Mapping = null;

pub fn linuxStackTop() ?usize {
    return (linuxMapping() orelse return null).hi;
}

fn linuxMapping() ?Mapping {
    if (linux_mapping) |m| return m;
    const linux = std.os.linux;
    const rc = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    // 1行ずつ調べる。行は "開始-終了 権限 ... [stack]"
    var buf: [8192]u8 = undefined;
    var len: usize = 0;
    const here = @frameAddress();
    while (true) {
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (linux.errno(n) != .SUCCESS) return null;
        len += n;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, buf[0..len], start, '\n')) |nl| : (start = nl + 1) {
            if (parseStackLine(buf[start..nl], here)) |m| {
                linux_mapping = m;
                return m;
            }
        }
        if (n == 0) return null;
        // 残りの途中の行を先頭に寄せる（1行がバッファより長ければ捨てる）
        if (start == 0 and len == buf.len) {
            len = 0;
        } else {
            std.mem.copyForwards(u8, buf[0 .. len - start], buf[start..len]);
            len -= start;
        }
    }
}

/// /proc/self/maps の1行が、今のフレームを含む領域なら、その範囲を返す。
/// [stack] の行だけを見るのではなく、今のフレームのアドレスを含む行を選ぶ（[stack] の名前がない環境にも対応する）
fn parseStackLine(line: []const u8, here: usize) ?Mapping {
    const dash = std.mem.indexOfScalar(u8, line, '-') orelse return null;
    const space = std.mem.indexOfScalarPos(u8, line, dash, ' ') orelse return null;
    const lo = std.fmt.parseInt(usize, line[0..dash], 16) catch return null;
    const hi = std.fmt.parseInt(usize, line[dash + 1 .. space], 16) catch return null;
    if (here >= lo and here < hi) return .{ .lo = lo, .hi = hi };
    return null;
}

test "parseStackLine picks the region that contains the frame" {
    try std.testing.expectEqual(@as(?Mapping, .{ .lo = 0x7ffc0000, .hi = 0x7ffd0000 }), parseStackLine("7ffc0000-7ffd0000 rw-p 00000000 00:00 0 [stack]", 0x7ffc1234));
    try std.testing.expectEqual(@as(?Mapping, null), parseStackLine("7ffc0000-7ffd0000 rw-p 00000000 00:00 0 [stack]", 0x1000));
    try std.testing.expectEqual(@as(?Mapping, null), parseStackLine("garbage", 0x1000));
}

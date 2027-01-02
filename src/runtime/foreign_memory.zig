//! 外部メモリの表（docs/ffi.ja.md §4）。GC の走査対象となる値は持たない。
//! 表が伸びても、ビューや C の呼び出し中の記録は番号と世代で引き直せる。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Region = extern struct {
    index: u32,
    generation: u32,
    offset: usize,
    len: usize,
};

const Slot = struct {
    generation: u32,
    data: ?[]align(8) u8,
    next: ?u32 = null,
    calls: usize = 0,
    loans: usize = 0,
};

pub const Table = struct {
    slots: std.ArrayList(Slot) = .empty,
    first_free: ?u32 = null,
    current: usize = 0,
    peak: usize = 0,
    live: usize = 0,

    /// GC では解放しない。処理系の終了時に残った領域を表と一緒に解放する。
    pub fn deinit(t: *Table, gpa: Allocator) void {
        for (t.slots.items) |s| {
            if (s.data) |data| gpa.free(data);
        }
        t.slots.deinit(gpa);
    }

    pub fn allocate(t: *Table, gpa: Allocator, len: usize) !Region {
        if (len > std.math.maxInt(isize)) return error.Overflow;
        const total = try std.math.add(usize, t.current, len);
        const index = t.first_free orelse std.math.cast(u32, t.slots.items.len) orelse return error.Overflow;
        const data = try gpa.alignedAlloc(u8, .@"8", len);
        errdefer gpa.free(data);
        if (t.first_free != null) {
            const s = &t.slots.items[index];
            t.first_free = s.next;
            s.* = .{ .generation = s.generation + 1, .data = data };
        } else {
            try t.slots.append(gpa, .{ .generation = 1, .data = data });
        }
        t.current = total;
        t.peak = @max(t.peak, total);
        t.live += 1;
        return .{ .index = index, .generation = t.slots.items[index].generation, .offset = 0, .len = len };
    }

    fn lookup(t: *Table, r: Region) !*Slot {
        if (r.index >= t.slots.items.len) return error.InvalidRegion;
        const s = &t.slots.items[r.index];
        if (s.generation != r.generation) return error.InvalidRegion;
        const data = s.data orelse return error.InvalidRegion;
        if (r.offset > data.len or r.len > data.len - r.offset) return error.InvalidRegion;
        return s;
    }

    pub fn bytes(t: *Table, r: Region) ![]u8 {
        const s = try t.lookup(r);
        return s.data.?[r.offset..][0..r.len];
    }

    pub fn free(t: *Table, gpa: Allocator, r: Region) !void {
        const s = try t.lookup(r);
        const data = s.data.?;
        if (r.offset != 0 or r.len != data.len) return error.InvalidRegion;
        if (s.calls != 0 or s.loans != 0) return error.InUse;
        gpa.free(data);
        t.current -= r.len;
        t.live -= 1;
        s.data = null;
        // 上限に達した枠は空きの一覧につながず、古い世代の復活を防ぐ。
        if (s.generation != std.math.maxInt(u32)) {
            s.next = t.first_free;
            t.first_free = r.index;
        }
    }

    pub fn acquire(t: *Table, r: Region) !void {
        const s = try t.lookup(r);
        s.calls = try std.math.add(usize, s.calls, 1);
    }

    pub fn release(t: *Table, r: Region) void {
        const s = t.lookup(r) catch unreachable;
        s.calls -= 1;
    }

    // return-memory で C の呼び出し分を取り消せないように別々に数える。
    pub fn lend(t: *Table, r: Region) !void {
        const s = try t.lookup(r);
        s.loans = try std.math.add(usize, s.loans, 1);
    }

    pub fn giveBack(t: *Table, r: Region) !void {
        const s = try t.lookup(r);
        if (s.loans == 0) return error.NotLent;
        s.loans -= 1;
    }
};

const testing = std.testing;

test "外部メモリの空の範囲と大きさの桁あふれ" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const empty = try t.allocate(testing.allocator, 0);
    try testing.expectEqual(@as(usize, 0), (try t.bytes(empty)).len);
    const owner = try t.allocate(testing.allocator, 8);
    var view = owner;
    view.offset = 8;
    view.len = 0;
    try testing.expectEqual(@as(usize, 0), (try t.bytes(view)).len);
    view.len = std.math.maxInt(usize);
    try testing.expectError(error.InvalidRegion, t.bytes(view));
    view.offset = std.math.maxInt(usize);
    view.len = 1;
    try testing.expectError(error.InvalidRegion, t.bytes(view));
    try testing.expectError(error.Overflow, t.allocate(testing.allocator, std.math.maxInt(usize)));
    try t.free(testing.allocator, owner);
    try testing.expectEqual(@as(usize, 1), t.live);
    try testing.expectEqual(@as(usize, 0), t.current);
    try testing.expectEqual(@as(usize, 8), t.peak);
    try t.free(testing.allocator, empty);
}

test "外部メモリの世代番号が上限に達した枠は再利用しない" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const first = try t.allocate(testing.allocator, 8);
    try t.free(testing.allocator, first);
    t.slots.items[first.index].generation = std.math.maxInt(u32) - 1;
    const last = try t.allocate(testing.allocator, 8);
    try testing.expectEqual(first.index, last.index);
    try testing.expectEqual(std.math.maxInt(u32), last.generation);
    try testing.expectError(error.InvalidRegion, t.bytes(first));
    try t.free(testing.allocator, last);
    const next = try t.allocate(testing.allocator, 8);
    try testing.expect(next.index != first.index);
    try testing.expectError(error.InvalidRegion, t.bytes(last));
    try testing.expectError(error.InvalidRegion, t.free(testing.allocator, first));
}

test "外部メモリの使用中と貸し出し中を持ち主ごとに数える" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const owner = try t.allocate(testing.allocator, 8);
    var view = owner;
    view.offset = 2;
    view.len = 6;
    try t.acquire(view);
    try t.acquire(owner);
    try t.lend(view);
    try t.giveBack(owner);
    try testing.expectError(error.NotLent, t.giveBack(view));
    t.release(owner);
    try testing.expectError(error.InUse, t.free(testing.allocator, owner));
    try t.lend(owner);
    t.release(view);
    try testing.expectError(error.InUse, t.free(testing.allocator, owner));
    try t.giveBack(owner);
    try t.free(testing.allocator, owner);
    try testing.expectError(error.InvalidRegion, t.acquire(view));
}

test "外部メモリの表が再入中に伸びても、外側の呼び出しが終わるまで解放できない" {
    var t: Table = .{};
    defer t.deinit(testing.allocator);
    const owner = try t.allocate(testing.allocator, 8);
    const addr = (try t.bytes(owner)).ptr;
    try t.acquire(owner);
    const capacity = t.slots.capacity;
    while (t.slots.items.len <= capacity) _ = try t.allocate(testing.allocator, 8);
    try t.acquire(owner);
    try testing.expectError(error.InUse, t.free(testing.allocator, owner));
    t.release(owner);
    try testing.expectError(error.InUse, t.free(testing.allocator, owner));
    try testing.expectEqual(addr, (try t.bytes(owner)).ptr);
    t.release(owner);
    try t.free(testing.allocator, owner);
}

fn allocateAndDestroy(gpa: Allocator) !void {
    var t: Table = .{};
    defer t.deinit(gpa);
    _ = try t.allocate(gpa, 16);
    _ = try t.allocate(gpa, 32);
}

test "外部メモリと表の確保に失敗しても領域を残さない" {
    try testing.checkAllAllocationFailures(testing.allocator, allocateAndDestroy, .{});
}

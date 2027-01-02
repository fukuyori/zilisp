//! handle と外部メモリの操作（docs/ffi.ja.md §3.4・§4）。型の幅・値の変換は C 呼び出しと共用する。
const std = @import("std");
const Value = @import("../values/value.zig").Value;
const object = @import("../values/object.zig");
const Memory = object.ForeignMemory;
const Pointer = object.ForeignPointer;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const Region = @import("../runtime/foreign_memory.zig").Region;
const Handle = @import("../runtime/roots.zig").Handle;
const loader = @import("../platform/ffi_loader.zig");
const ffi = @import("ffi.zig");
const numbers = @import("numbers.zig");

fn noHandles(th: *Thread) Value {
    return th.signal(.unimplemented, "この環境では FFI の handle を使えません", Value.nil, Value.unbound);
}

fn invalidHandle(th: *Thread, v: Value) Value {
    return th.signal(.simple_error, "不正な handle または解放済みの handle です", v, Value.unbound);
}

// 処理系内部のルートを整数から操作できないよう、専用の表を使う。
pub fn makeHandle(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    if (!loader.supported) return noHandles(th);
    const h = th.rt.handles.register(args[0]) catch return th.outOfMemory();
    const v = numbers.fromI128(th, h.toInt());
    // 世代番号が大きい場合は bignum の確保が必要になる。
    if (v == Value.unwind) _ = th.rt.handles.unregister(h);
    return v;
}

pub fn handleValue(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    if (!loader.supported) return noHandles(th);
    const n = ffi.intValue(u64, args[0]) orelse return invalidHandle(th, args[0]);
    return th.rt.handles.get(Handle.fromInt(n)) orelse invalidHandle(th, args[0]);
}

pub fn freeHandle(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    if (!loader.supported) return noHandles(th);
    const n = ffi.intValue(u64, args[0]) orelse return invalidHandle(th, args[0]);
    if (!th.rt.handles.unregister(Handle.fromInt(n))) return invalidHandle(th, args[0]);
    return Value.nil;
}

pub fn fail(th: *Thread, message: []const u8, v: Value) Value {
    return th.signal(.foreign_memory_error, message, v, Value.unbound);
}

fn bounds(th: *Thread, v: Value) Value {
    return fail(th, "外部メモリの範囲を超えています", v);
}

fn index(th: *Thread, v: Value) ?usize {
    if (ffi.intValue(usize, v)) |i| return i;
    _ = fail(th, "個数・位置・長さには 0 以上で表せる範囲の整数を指定してください", v);
    return null;
}

fn fixedType(th: *Thread, v: Value) ?ffi.Type {
    if (ffi.Type.parse(th, v)) |t| switch (t) {
        .string, .wide_string, .void_ => {},
        else => return t,
    };
    _ = fail(th, "外部メモリに使えない型です", v);
    return null;
}

fn memory(th: *Thread, v: Value) ?*Memory {
    if (Runtime.kindOf(v) == .foreign_memory) return Memory.of(v);
    const pkg = th.rt.findPackageGlobal("ZILISP-FFI").?;
    _ = th.typeError(v, th.rt.findSymbol(pkg, "FOREIGN-MEMORY").?.symbol);
    return null;
}

pub fn regionOf(v: Value) ?Region {
    if (Runtime.kindOf(v) == .foreign_memory) return Memory.of(v).region;
    if (ffi.hasRole(v, .data)) {
        const r = Pointer.of(v).region;
        if (r.generation != 0) return r;
    }
    return null;
}

fn bytes(th: *Thread, v: Value, r: Region) ?[]u8 {
    return th.rt.foreign_memory.bytes(r) catch {
        _ = fail(th, "外部メモリは解放されています", v);
        return null;
    };
}

pub fn checkedAddress(th: *Thread, v: Value, r: Region) ?usize {
    const data = bytes(th, v, r) orelse return null;
    if (data.len == 0) {
        _ = bounds(th, v);
        return null;
    }
    return @intFromPtr(data.ptr);
}

pub fn alloc(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const t = fixedType(th, args[0]) orelse return Value.unwind;
    const count = index(th, args[1]) orelse return Value.unwind;
    const width = t.kind().size();
    const len = std.math.mul(usize, count, width) catch return fail(th, "外部メモリの大きさが表せません", args[1]);
    const bits: u64 = if (args.len == 3) ffi.argument(th, th.rt.gpa, t, args[2]) orelse return Value.unwind else 0;
    const table = &th.rt.foreign_memory;
    const r = table.allocate(th.rt.gpa, len) catch |err| return fail(th, switch (err) {
        error.Overflow => "外部メモリの大きさが表せません",
        error.OutOfMemory => "外部メモリを確保できません",
    }, args[1]);
    const m = th.rt.heap.create(Memory, 0) catch {
        table.free(th.rt.gpa, r) catch unreachable;
        return th.outOfMemory();
    };
    m.* = .{ .header = .{ .kind = .foreign_memory }, .region = r, .view = false };
    const data = table.bytes(r) catch unreachable;
    if (bits == 0 or width == 1) {
        @memset(data, @truncate(bits));
    } else {
        for (0..count) |i| @memcpy(data[i * width ..][0..width], std.mem.asBytes(&bits)[0..width]);
    }
    return Value.fromPointer(m, .other);
}

pub fn free(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const m = memory(th, args[0]) orelse return Value.unwind;
    if (m.view) return fail(th, "ビューは解放できません", args[0]);
    th.rt.foreign_memory.free(th.rt.gpa, m.region) catch |err| return fail(th, switch (err) {
        error.InUse => "使用中または貸し出し中の外部メモリです",
        error.InvalidRegion => "外部メモリは既に解放されています",
    }, args[0]);
    return Value.nil;
}

/// 範囲の分からない生のアドレスでは NULL とアドレス計算の桁あふれだけを防ぐ。
fn access(th: *Thread, v: Value, offset: usize, width: usize) ?[]u8 {
    if (regionOf(v)) |r| {
        const data = bytes(th, v, r) orelse return null;
        if (offset <= data.len and width <= data.len - offset) return data[offset..][0..width];
    } else if (ffi.hasRole(v, .data)) {
        const addr = Pointer.of(v).address;
        const room = std.math.maxInt(usize) - addr;
        if (addr != 0 and offset <= room and width <= room - offset) {
            const p: [*]u8 = @ptrFromInt(addr + offset);
            return p[0..width];
        }
    } else {
        _ = memory(th, v);
        return null;
    }
    _ = bounds(th, v);
    return null;
}

pub fn ref(th: *Thread, args: []const Value) Value {
    const t = fixedType(th, args[1]) orelse return Value.unwind;
    const offset = index(th, args[2]) orelse return Value.unwind;
    const data = access(th, args[0], offset, t.kind().size()) orelse return Value.unwind;
    // 対象はすべてリトルエンディアン。バイト単位で複製し、境界に依存しない。
    var bits: u64 = 0;
    @memcpy(std.mem.asBytes(&bits)[0..data.len], data);
    return ffi.resultValue(th, t, bits);
}

pub fn set(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const t = fixedType(th, args[1]) orelse return Value.unwind;
    const offset = index(th, args[2]) orelse return Value.unwind;
    const data = access(th, args[0], offset, t.kind().size()) orelse return Value.unwind;
    const bits = ffi.argument(th, th.rt.gpa, t, args[3]) orelse return Value.unwind;
    @memcpy(data, std.mem.asBytes(&bits)[0..data.len]);
    return args[3];
}

pub fn view(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    var r = (memory(th, args[0]) orelse return Value.unwind).region;
    const offset = index(th, args[1]) orelse return Value.unwind;
    const len = index(th, args[2]) orelse return Value.unwind;
    _ = bytes(th, args[0], r) orelse return Value.unwind;
    if (offset > r.len or len > r.len - offset) return bounds(th, args[0]);
    r.offset += offset;
    r.len = len;
    const m = th.rt.heap.create(Memory, 0) catch return th.outOfMemory();
    m.* = .{ .header = .{ .kind = .foreign_memory }, .region = r, .view = true };
    return Value.fromPointer(m, .other);
}

pub fn pointer(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    var r = (memory(th, args[0]) orelse return Value.unwind).region;
    const offset = index(th, args[1]) orelse return Value.unwind;
    if (offset >= r.len) return bounds(th, args[1]);
    r.offset += offset;
    r.len -= offset;
    const addr = checkedAddress(th, args[0], r) orelse return Value.unwind;
    const p = th.rt.heap.create(Pointer, 0) catch return th.outOfMemory();
    p.* = .{ .header = .{ .kind = .foreign_pointer }, .address = addr, .role = .data, .region = r };
    return Value.fromPointer(p, .other);
}

fn buffer(th: *Thread, v: Value) ?[]u8 {
    return bytes(th, v, (memory(th, v) orelse return null).region);
}

pub fn copy(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const dest = buffer(th, args[0]) orelse return Value.unwind;
    const src = buffer(th, args[1]) orelse return Value.unwind;
    const len = index(th, args[2]) orelse return Value.unwind;
    if (len > dest.len) return bounds(th, args[0]);
    if (len > src.len) return bounds(th, args[1]);
    @memmove(dest[0..len], src[0..len]);
    return args[0];
}

pub fn fill(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const data = buffer(th, args[0]) orelse return Value.unwind;
    const byte = ffi.argument(th, th.rt.gpa, .uint8, args[1]) orelse return Value.unwind;
    @memset(data, @intCast(byte));
    return args[0];
}

pub fn size(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const data = buffer(th, args[0]) orelse return Value.unwind;
    return numbers.fromI128(th, data.len);
}

pub fn lend(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const m = memory(th, args[0]) orelse return Value.unwind;
    th.rt.foreign_memory.lend(m.region) catch return fail(th, "外部メモリを貸し出せません", args[0]);
    return args[0];
}

pub fn giveBack(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const m = memory(th, args[0]) orelse return Value.unwind;
    th.rt.foreign_memory.giveBack(m.region) catch return fail(th, "貸し出し中の外部メモリではありません", args[0]);
    return args[0];
}

pub fn statistics(th: *Thread, _: []const Value) Value {
    const table = &th.rt.foreign_memory;
    const current = numbers.fromI128(th, table.current);
    if (current == Value.unwind) return current;
    const peak = numbers.fromI128(th, table.peak);
    if (peak == Value.unwind) return peak;
    th.mv[1] = peak;
    th.mv[2] = Value.fromFixnum(@intCast(table.live));
    th.mv_count = 3;
    return current;
}

test "FFI handle は 64 ビットすべてを保持し、古い世代では解放できない" {
    const testing = std.testing;
    const rt = try Runtime.create(testing.allocator);
    defer rt.destroy();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const th = try Thread.create(rt, &out.writer, .{});
    defer th.destroy();
    if (!loader.supported) {
        for ([_]@TypeOf(&makeHandle){ &makeHandle, &handleValue, &freeHandle }) |op| {
            th.clearError();
            try testing.expectEqual(Value.unwind, op(th, &.{Value.nil}));
            try testing.expect(th.err.kind == .unimplemented);
        }
        return;
    }
    const first = makeHandle(th, &.{Value.nil});
    try testing.expectEqual(Value.nil, handleValue(th, &.{first}));
    try testing.expectEqual(Value.nil, freeHandle(th, &.{first}));
    const slot = Handle.fromInt(ffi.intValue(u64, first).?).index;
    rt.handles.generations.items[slot] = std.math.maxInt(u32) - 1;
    const last = makeHandle(th, &.{try rt.cons(Value.fromFixnum(42), Value.nil)});
    const expected: Handle = .{ .index = slot, .generation = std.math.maxInt(u32) };
    try testing.expectEqual(expected.toInt(), ffi.intValue(u64, last).?);
    try testing.expectEqual(Value.unwind, freeHandle(th, &.{first}));
    try testing.expect(th.err.kind == .simple_error);
    th.clearError();
    rt.collect();
    const cell = handleValue(th, &.{last});
    try testing.expect(cell.isCons());
    try testing.expectEqual(Value.fromFixnum(42), Runtime.consPtr(cell).car);
    try testing.expectEqual(Value.nil, freeHandle(th, &.{last}));
    try testing.expectEqual(@as(usize, 0), rt.handles.live);
}

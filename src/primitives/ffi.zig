//! C の型と Lisp の値の変換（docs/ffi.ja.md §3）。ライブラリと関数の表は
//! Lisp 側に置く。アドレスを数値から作る操作は公開しない。

const std = @import("std");
const Value = @import("../values/value.zig").Value;
const Pointer = @import("../values/object.zig").ForeignPointer;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const Handle = @import("../runtime/roots.zig").Handle;
const loader = @import("../platform/ffi_loader.zig");
const abi = @import("../platform/ffi_call.zig");
const arrays = @import("arrays.zig");
const numbers = @import("numbers.zig");
const memory = @import("foreign_memory.zig");
const Region = @import("../runtime/foreign_memory.zig").Region;

fn keyword(th: *Thread, v: Value, name: []const u8) bool {
    return th.rt.keyword.external.get(name) == v;
}

fn cl(th: *Thread, name: []const u8) Value {
    return th.rt.findSymbol(th.rt.cl, name).?.symbol;
}

fn invalid(th: *Thread, msg: []const u8, v: Value) Value {
    return th.signal(.simple_error, msg, v, Value.unbound);
}

fn pointer(th: *Thread, role: Pointer.Role, addr: usize) Value {
    const p = th.rt.heap.create(Pointer, 0) catch return th.outOfMemory();
    p.* = .{ .header = .{ .kind = .foreign_pointer }, .address = addr, .role = role };
    return Value.fromPointer(p, .other);
}

pub fn hasRole(v: Value, role: Pointer.Role) bool {
    return Runtime.kindOf(v) == .foreign_pointer and Pointer.of(v).role == role;
}

fn dataAddress(th: *Thread, v: Value) ?usize {
    if (hasRole(v, .data)) {
        if (memory.regionOf(v)) |r| return memory.checkedAddress(th, v, r);
        return Pointer.of(v).address;
    }
    const pkg = th.rt.findPackageGlobal("ZILISP-FFI").?;
    _ = th.typeError(v, th.rt.findSymbol(pkg, "FOREIGN-POINTER").?.symbol);
    return null;
}

pub fn nullPointer(th: *Thread, _: []const Value) Value {
    th.mv_count = 1;
    return pointer(th, .data, 0);
}

pub fn address(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    return numbers.fromI128(th, dataAddress(th, args[0]) orelse return Value.unwind);
}

pub fn lastError(th: *Thread, _: []const Value) Value {
    th.mv_count = 1;
    return Value.fromFixnum(th.last_foreign_error);
}

/// fill-pointer までを複製する。失敗は通知済み。
fn copyString(th: *Thread, alloc: std.mem.Allocator, v: Value) ?[:0]u8 {
    if (!arrays.isStringLike(v)) {
        _ = th.typeError(v, cl(th, "STRING"));
        return null;
    }
    const view = arrays.vectorView(v).?;
    const s = Runtime.stringPtr(view.data);
    var buf: std.ArrayList(u8) = .empty;
    for (0..view.len) |i| {
        const cp = s.charAt(i);
        if (cp == 0) {
            _ = invalid(th, "C に渡す文字列に NUL が含まれています", v);
            return null;
        }
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &bytes) catch {
            _ = invalid(th, "UTF-8 に変換できない文字です", v);
            return null;
        };
        buf.appendSlice(alloc, bytes[0..n]) catch {
            _ = th.outOfMemory();
            return null;
        };
    }
    return buf.toOwnedSliceSentinel(alloc, 0) catch {
        _ = th.outOfMemory();
        return null;
    };
}

pub fn open(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    if (!loader.supported) return th.signal(.unimplemented, "この環境では共有ライブラリを使えません", args[0], Value.unbound);
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const name = copyString(th, arena.allocator(), args[0]) orelse return Value.unwind;
    return pointer(th, .library, loader.open(name) orelse return Value.nil);
}

pub fn lookup(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    if (!hasRole(args[0], .library)) return invalid(th, "ライブラリのハンドルではありません", args[0]);
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const name = copyString(th, arena.allocator(), args[1]) orelse return Value.unwind;
    return pointer(th, .function, loader.lookup(Pointer.of(args[0]).address, name) orelse return Value.nil);
}

pub const Type = enum {
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    int64,
    uint64,
    float,
    double,
    boolean,
    pointer,
    string,
    wide_string,
    void_,

    pub fn kind(t: Type) abi.Kind {
        return switch (t) {
            .int8 => .i8_,
            .uint8 => .u8_,
            .int16 => .i16_,
            .uint16 => .u16_,
            .int32, .boolean => .i32_,
            .uint32 => .u32_,
            .int64 => .i64_,
            .uint64, .pointer, .string, .wide_string => .u64_,
            .float => .float,
            .double => .double,
            .void_ => .void_,
        };
    }

    fn integer(comptime t: Type) type {
        return switch (t) {
            .int8 => i8,
            .uint8 => u8,
            .int16 => i16,
            .uint16 => u16,
            .int32 => i32,
            .uint32 => u32,
            .int64 => i64,
            .uint64 => u64,
            else => unreachable,
        };
    }

    pub fn parse(th: *Thread, v: Value) ?Type {
        const names = [_]struct { []const u8, Type }{
            .{ "INT8", .int8 },
            .{ "UINT8", .uint8 },
            .{ "INT16", .int16 },
            .{ "UINT16", .uint16 },
            .{ "INT32", .int32 },
            .{ "UINT32", .uint32 },
            .{ "INT64", .int64 },
            .{ "UINT64", .uint64 },
            .{ "INT", .int32 },
            .{ "UINT", .uint32 },
            .{ "SIZE", .uint64 },
            .{ "LONG", if (@sizeOf(c_long) == 4) .int32 else .int64 },
            .{ "ULONG", if (@sizeOf(c_ulong) == 4) .uint32 else .uint64 },
            .{ "FLOAT", .float },
            .{ "DOUBLE", .double },
            .{ "BOOLEAN", .boolean },
            .{ "POINTER", .pointer },
            .{ "STRING", .string },
            .{ "WIDE-STRING", .wide_string },
            .{ "VOID", .void_ },
        };
        for (names) |entry| if (keyword(th, v, entry[0])) return entry[1];
        return null;
    }
};

const Signature = struct {
    result: Type,
    params: [16]Type = undefined,
    len: usize = 0,

    fn parse(th: *Thread, spec: Value) ?Signature {
        if (!spec.isCons()) return null;
        const ret = Type.parse(th, Runtime.consPtr(spec).car) orelse return null;
        if (ret == .string or ret == .wide_string) return null;
        var sig: Signature = .{ .result = ret };
        var rest = Runtime.consPtr(spec).cdr;
        while (rest.isCons()) : (rest = Runtime.consPtr(rest).cdr) {
            if (sig.len == sig.params.len) return null;
            const t = Type.parse(th, Runtime.consPtr(rest).car) orelse return null;
            if (t == .void_) return null;
            sig.params[sig.len] = t;
            sig.len += 1;
        }
        return if (rest == Value.nil) sig else null;
    }
};

fn badSignature(th: *Thread, spec: Value) Value {
    return th.signal(.program_error, "C の関数の型または引数の個数が正しくありません", spec, Value.unbound);
}

pub fn check(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    _ = Signature.parse(th, args[0]) orelse return badSignature(th, args[0]);
    return Value.nil;
}

pub fn intValue(comptime T: type, v: Value) ?T {
    if (v.isFixnum()) return std.math.cast(T, v.asFixnum());
    if (Runtime.kindOf(v) == .bignum) return Runtime.bignumConst(v).toInt(T) catch null;
    return null;
}

fn integerError(th: *Thread, comptime T: type, v: Value) Value {
    const name = if (@typeInfo(T).int.signedness == .signed) "SIGNED-BYTE" else "UNSIGNED-BYTE";
    const width = th.rt.cons(Value.fromFixnum(@bitSizeOf(T)), Value.nil) catch return th.outOfMemory();
    const spec = th.rt.cons(cl(th, name), width) catch return th.outOfMemory();
    return th.typeError(v, spec);
}

pub fn argument(th: *Thread, alloc: std.mem.Allocator, t: Type, v: Value) ?u64 {
    switch (t) {
        .void_ => unreachable,
        .boolean => return @intFromBool(v != Value.nil),
        .pointer => {
            if (Runtime.kindOf(v) == .foreign_memory) return memory.checkedAddress(th, v, memory.regionOf(v).?);
            return dataAddress(th, v);
        },
        .string, .wide_string => {
            const s = copyString(th, alloc, v) orelse return null;
            if (t == .string) return @intFromPtr(s.ptr);
            const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, s) catch {
                _ = th.outOfMemory();
                return null;
            };
            return @intFromPtr(wide.ptr);
        },
        .float => {
            if (v.isSingleFloat()) return @as(u32, @bitCast(v.asSingle()));
            _ = th.typeError(v, cl(th, "SINGLE-FLOAT"));
        },
        .double => {
            if (Runtime.kindOf(v) == .double_float) return @bitCast(Runtime.doubleValue(v));
            _ = th.typeError(v, cl(th, "DOUBLE-FLOAT"));
        },
        inline else => |tag| {
            const T = tag.integer();
            if (intValue(T, v)) |x| {
                if (@typeInfo(T).int.signedness == .signed) return @bitCast(@as(i64, x));
                return x;
            }
            _ = integerError(th, T, v);
        },
    }
    return null;
}

pub fn resultValue(th: *Thread, t: Type, bits: u64) Value {
    th.mv_count = 1;
    switch (t) {
        .void_ => {
            th.mv_count = 0;
            return Value.nil;
        },
        .string, .wide_string => unreachable,
        .pointer => return pointer(th, .data, bits),
        .boolean => return th.rt.boolean(@as(u32, @truncate(bits)) != 0),
        .float => return Value.fromSingle(@bitCast(@as(u32, @truncate(bits)))),
        .double => return th.rt.makeDouble(@bitCast(bits)) catch th.outOfMemory(),
        inline else => |tag| {
            // 戻り値の上位には別の値が残ることがある。幅を切ってから符号を解釈する。
            const T = tag.integer();
            const U = @Int(.unsigned, @bitSizeOf(T));
            const n: T = @bitCast(@as(U, @truncate(bits)));
            return numbers.fromI128(th, n);
        },
    }
}

pub fn call(th: *Thread, args: []const Value) Value {
    if (!loader.supported) return th.signal(.unimplemented, "この環境では C の関数を呼べません", Value.nil, Value.unbound);
    if (!hasRole(args[0], .function)) return invalid(th, "C の関数ではありません", args[0]);
    const sig = Signature.parse(th, args[1]) orelse return badSignature(th, args[1]);
    if (args.len != sig.len + 2) return th.argCountError(args[0], @intCast(args.len - 2));

    // 変換中のエラー通知で Lisp の handler が動く。引数をすべて保護し、
    // 非局所脱出（Value.unwind）のときも一時の文字列をまとめて解放する。
    var roots: [18]Handle = undefined;
    var count: usize = 0;
    defer for (roots[0..count]) |h| {
        _ = th.rt.roots.unregister(h);
    };
    for (args) |v| {
        roots[count] = th.rt.roots.register(v) catch return th.outOfMemory();
        count += 1;
    }
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    var kinds: [16]abi.Kind = undefined;
    var values: [16]u64 = undefined;
    // handler・コールバックが表を拡張しても、番号と世代で元の枠を探せる。
    var held: [16]Region = undefined;
    var used: usize = 0;
    defer for (held[0..used]) |r| th.rt.foreign_memory.release(r);
    for (args[2..], 0..) |v, i| {
        const t = sig.params[i];
        kinds[i] = t.kind();
        values[i] = argument(th, arena.allocator(), t, v) orelse return Value.unwind;
        if (t == .pointer) {
            if (memory.regionOf(v)) |r| {
                th.rt.foreign_memory.acquire(r) catch return memory.fail(th, "外部メモリを使用できません", v);
                held[used] = r;
                used += 1;
            }
        }
    }
    const r = abi.call(Pointer.of(args[0]).address, kinds[0..sig.len], values[0..sig.len], sig.result.kind());
    th.last_foreign_error = r.err;
    return resultValue(th, sig.result, r.bits);
}

/// 持ち主があるときは NUL の探索も残りの符号単位数で打ち切る。
fn units(comptime T: type, th: *Thread, v: Value, addr: usize, len: ?usize) ?[]const T {
    const p: [*]const T = @ptrFromInt(addr);
    if (memory.regionOf(v)) |r| {
        const limit = r.len / @sizeOf(T);
        if (len) |n| {
            if (n <= limit) return p[0..n];
        } else if (std.mem.findScalar(T, p[0..limit], 0)) |n| return p[0..n];
        _ = memory.fail(th, "外部メモリの範囲内で文字列を読み取れません", v);
        return null;
    }
    if (len) |n| {
        if (n > (std.math.maxInt(usize) - addr) / @sizeOf(T)) {
            _ = invalid(th, "文字列の長さが大きすぎます", v);
            return null;
        }
        return p[0..n];
    }
    return std.mem.span(@as([*:0]const T, @ptrFromInt(addr)));
}

pub fn string(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const addr = dataAddress(th, args[0]) orelse return Value.unwind;
    if (addr == 0) return invalid(th, "NULL から文字列は読めません", args[0]);
    const len: ?usize = if (args[1] == Value.nil) null else intValue(usize, args[1]) orelse return integerError(th, usize, args[1]);
    const wide = keyword(th, args[2], "UTF-16");
    if (!wide and !keyword(th, args[2], "UTF-8")) return invalid(th, "文字コードは :UTF-8 または :UTF-16 です", args[2]);
    if (wide) {
        if (addr % 2 != 0) return invalid(th, "UTF-16 のアドレスが奇数です", args[0]);
        const text = units(u16, th, args[0], addr, len) orelse return Value.unwind;
        const bytes = std.unicode.utf16LeToUtf8Alloc(th.rt.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return th.outOfMemory(),
            else => return invalid(th, "UTF-16 の文字列が正しくありません", args[0]),
        };
        defer th.rt.gpa.free(bytes);
        return th.rt.makeString(bytes) catch th.outOfMemory();
    }
    const bytes = units(u8, th, args[0], addr, len) orelse return Value.unwind;
    if (!std.unicode.utf8ValidateSlice(bytes)) return invalid(th, "UTF-8 の文字列が正しくありません", args[0]);
    return th.rt.makeString(bytes) catch th.outOfMemory();
}

//! OS と Lisp の間の変換。OS に渡す文字列の寿命は呼び出しの終了まで。
const std = @import("std");
const Value = @import("../values/value.zig").Value;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const env = @import("../platform/environment.zig");
const program = @import("../platform/program.zig");
const version = @import("../version.zig");
const paths = @import("pathnames.zig");
const arrays = @import("arrays.zig");
const numbers = @import("numbers.zig");
const Allocator = std.mem.Allocator;

fn keyword(th: *Thread, v: Value, name: []const u8) bool {
    return th.rt.keyword.external.get(name) == v;
}

fn invalid(th: *Thread, message: []const u8, v: Value) Value {
    return th.signal(.simple_error, message, v, Value.unbound);
}

fn string(th: *Thread, a: Allocator, v: Value, allow_nul: bool) ?[]const u8 {
    if (!arrays.isStringLike(v)) {
        _ = th.typeError(v, th.rt.findSymbol(th.rt.cl, "STRING").?.symbol);
        return null;
    }
    const bytes = paths.stringUtf8(a, v) catch {
        _ = th.outOfMemory();
        return null;
    };
    if (!allow_nul and std.mem.indexOfScalar(u8, bytes, 0) != null) {
        _ = invalid(th, "OS に渡す文字列に NUL が含まれています", v);
        return null;
    }
    return bytes;
}

fn nameOf(th: *Thread, a: Allocator, v: Value) ?[]const u8 {
    const name = string(th, a, v, false) orelse return null;
    if (!env.validName(name)) {
        _ = invalid(th, "環境変数の名前が正しくありません", v);
        return null;
    }
    return name;
}

fn makeString(th: *Thread, bytes: ?[]const u8) Value {
    const s = bytes orelse return Value.nil;
    if (!std.unicode.utf8ValidateSlice(s)) return invalid(th, "UTF-8 の文字列ではありません", Value.nil);
    return th.rt.makeString(s) catch th.outOfMemory();
}

pub fn getenv(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = nameOf(th, a, args[0]) orelse return Value.unwind;
    if (args.len == 1) return makeString(th, env.getenv(a, name) catch return invalid(th, "環境変数を読めません", args[0]));
    const value = if (args[1] == Value.nil) null else string(th, a, args[1], false) orelse return Value.unwind;
    env.setenv(a, name, value) catch return invalid(th, "環境変数を変更できません", args[0]);
    return args[1];
}

pub fn arguments(th: *Thread, _: []const Value) Value {
    th.mv_count = 1;
    const rt = th.rt;
    const root = rt.roots.register(Value.nil) catch return th.outOfMemory();
    defer _ = rt.roots.unregister(root);
    var i = rt.script_args.len;
    while (i != 0) {
        i -= 1;
        const cell = rt.cons(Value.nil, rt.roots.get(root).?) catch return th.outOfMemory();
        _ = rt.roots.set(root, cell);
        const arg = makeString(th, rt.script_args[i]);
        if (arg == Value.unwind) return arg;
        Runtime.consPtr(cell).car = arg;
    }
    return rt.roots.get(root).?;
}

fn directoryName(th: *Thread, v: Value) ?[]u8 {
    const path = paths.osName(th, v) orelse return null;
    if (std.mem.indexOfScalar(u8, path, 0) != null) {
        th.rt.gpa.free(path);
        _ = invalid(th, "パスに NUL が含まれています", v);
        return null;
    }
    return path;
}

pub fn currentDirectory(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const rt = th.rt;
    const io = rt.io orelse return invalid(th, "作業ディレクトリを扱えません", Value.nil);
    if (args.len != 0) {
        const path = directoryName(th, args[0]) orelse return Value.unwind;
        defer rt.gpa.free(path);
        env.setCurrentDirectory(io, path) catch return th.signal(.file_error, "作業ディレクトリを変更できません", args[0], Value.unbound);
    }
    const path = env.currentDirectory(io, rt.gpa) catch return invalid(th, "作業ディレクトリを取得できません", Value.nil);
    defer rt.gpa.free(path);
    return paths.fromOsPath(rt, path, true) catch th.outOfMemory();
}

pub fn info(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const k = args[0];
    if (keyword(th, k, "MACHINE-TYPE")) return makeString(th, env.machineType());
    if (keyword(th, k, "SOFTWARE-TYPE")) return makeString(th, env.softwareType());
    if (keyword(th, k, "IMPLEMENTATION")) return makeString(th, version.name);
    if (keyword(th, k, "VERSION")) return makeString(th, version.version);
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (keyword(th, k, "MACHINE-INSTANCE")) return makeString(th, env.machineInstance(a) catch null);
    if (keyword(th, k, "SOFTWARE-VERSION")) return makeString(th, env.softwareVersion(a) catch null);
    const home = (env.homeDirectory(a) catch null) orelse return Value.nil;
    return paths.fromOsPath(th.rt, home, true) catch th.outOfMemory();
}

fn outputMode(th: *Thread, v: Value, stderr: bool) ?program.Output {
    if (v == Value.nil) return .ignore;
    if (keyword(th, v, "STRING")) return .string;
    if (keyword(th, v, "INHERIT")) return .inherit;
    if (stderr and keyword(th, v, "OUTPUT")) return .output;
    _ = invalid(th, "子プロセスの出力先が正しくありません", v);
    return null;
}

fn listSize(th: *Thread, v: Value) ?usize {
    const n = @import("seqfns.zig").listLength_(th, &.{v});
    if (n == Value.unwind) return null;
    if (n == Value.nil) {
        _ = invalid(th, "循環リストは渡せません", Value.nil);
        return null;
    }
    return @intCast(n.asFixnum());
}

fn timeoutNs(th: *Thread, value: Value, out: *?u64) bool {
    out.* = null;
    if (value == Value.nil) return true;
    if (numbers.realp(th, &.{value}) == Value.nil) {
        _ = th.typeError(value, th.rt.syms.real);
        return false;
    }
    const ns = (numbers.hashF64(th, value) orelse return false) * std.time.ns_per_s;
    if (!(ns >= 0 and ns < 0x1p63)) {
        _ = invalid(th, "制限時間が範囲外です", value);
        return false;
    }
    out.* = @intFromFloat(@ceil(ns));
    return true;
}

pub fn runProgram(th: *Thread, args: []const Value) Value {
    th.mv_count = 1;
    const rt = th.rt;
    const io = rt.io orelse return invalid(th, "子プロセスを起動できません", args[0]);
    var arena = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const count = listSize(th, args[1]) orelse return Value.unwind;
    const argv = a.alloc([]const u8, count + 1) catch return th.outOfMemory();
    argv[0] = string(th, a, args[0], false) orelse return Value.unwind;
    if (argv[0].len == 0) return invalid(th, "プログラム名が空です", args[0]);
    var rest = args[1];
    for (argv[1..]) |*arg| {
        arg.* = string(th, a, Runtime.consPtr(rest).car, false) orelse return Value.unwind;
        rest = Runtime.consPtr(rest).cdr;
    }
    rest = args[6];
    _ = listSize(th, rest) orelse return Value.unwind;
    const replace = rest.isCons() and keyword(th, Runtime.consPtr(rest).car, "REPLACE");
    if (replace) rest = Runtime.consPtr(rest).cdr;
    var map = if (replace) std.process.Environ.Map.init(a) else env.snapshot(a) catch return invalid(th, "環境変数を取得できません", Value.nil);
    while (rest.isCons()) : (rest = Runtime.consPtr(rest).cdr) {
        const item = Runtime.consPtr(rest).car;
        if (!item.isCons()) return invalid(th, "環境変数は名前と値の対で指定します", item);
        const pair = Runtime.consPtr(item);
        const name = nameOf(th, a, pair.car) orelse return Value.unwind;
        const value = string(th, a, pair.cdr, false) orelse return Value.unwind;
        map.put(name, value) catch return th.outOfMemory();
    }
    var opts: program.Options = .{ .argv = argv, .environment = &map };
    if (args[2] != Value.nil) opts.input = if (keyword(th, args[2], "INHERIT")) .inherit else .{ .string = string(th, a, args[2], true) orelse return Value.unwind };
    opts.output = outputMode(th, args[3], false) orelse return Value.unwind;
    opts.stderr = outputMode(th, args[4], true) orelse return Value.unwind;
    if (!timeoutNs(th, args[7], &opts.timeout_ns)) return Value.unwind;
    if (args[5] != Value.nil) opts.directory = directoryName(th, args[5]) orelse return Value.unwind;
    defer if (opts.directory) |path| rt.gpa.free(path);
    const result = program.run(rt.gpa, io, opts) catch |err| switch (err) {
        error.Timeout => return rt.internKeyword("TIMEOUT") catch th.outOfMemory(),
        error.OutOfMemory => return th.outOfMemory(),
        error.InvalidUtf8 => return invalid(th, "子プロセスの出力が UTF-8 ではありません", args[0]),
        error.BatchFile => return invalid(th, "バッチファイルは実行できません", args[0]),
        else => return th.signal(.file_error, "子プロセスを実行できません", args[0], Value.unbound),
    };
    defer if (result.stdout) |s| rt.gpa.free(s);
    defer if (result.stderr) |s| rt.gpa.free(s);
    const out = makeString(th, result.stdout);
    if (out == Value.unwind) return out;
    const root = rt.roots.register(out) catch return th.outOfMemory();
    defer _ = rt.roots.unregister(root);
    const err = makeString(th, result.stderr);
    if (err == Value.unwind) return err;
    th.mv[1] = out;
    th.mv[2] = err;
    th.mv_count = 3;
    return Value.fromFixnum(result.code);
}

const Socket = @import("../platform/tcp.zig").Socket;
const streams = @import("streams.zig");

// OS の失敗は os.lisp で条件に変換する。
fn socketError(th: *Thread, err: anyerror) Value {
    const key: []const u8 = switch (err) {
        error.Timeout => "TIMEOUT",
        error.ConnectionRefused => "REFUSED",
        error.OutOfMemory => return th.outOfMemory(),
        else => "SOCKET-ERROR",
    };
    return th.rt.internKeyword(key) catch th.outOfMemory();
}

fn socketNumber(th: *Thread, v: Value) ?u16 {
    if (v.isFixnum()) if (std.math.cast(u16, v.asFixnum())) |n| return n;
    _ = invalid(th, "ポートとバックログは 0 から 65535 の整数で指定します", v);
    return null;
}

pub fn tcpConnect(th: *Thread, args: []const Value) Value {
    const io = th.rt.io orelse return socketError(th, error.NoIo);
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const host = string(th, arena.allocator(), args[0], false) orelse return Value.unwind;
    const port = socketNumber(th, args[1]) orelse return Value.unwind;
    var timeout: ?u64 = null;
    if (!timeoutNs(th, args[2], &timeout)) return Value.unwind;
    const sock = Socket.connect(io, host, port, timeout) catch |err| return socketError(th, err);
    return streams.makeSocket(th, sock, .tcp);
}

pub fn tcpListen(th: *Thread, args: []const Value) Value {
    var arena = std.heap.ArenaAllocator.init(th.rt.gpa);
    defer arena.deinit();
    const host = string(th, arena.allocator(), args[0], false) orelse return Value.unwind;
    const port = socketNumber(th, args[1]) orelse return Value.unwind;
    const backlog = socketNumber(th, args[2]) orelse return Value.unwind;
    const sock = Socket.listen(host, port, backlog, args[3] != Value.nil) catch |err| return socketError(th, err);
    return streams.makeSocket(th, sock, .tcp_listener);
}

pub fn tcpAccept(th: *Thread, args: []const Value) Value {
    const io = th.rt.io orelse return socketError(th, error.NoIo);
    const listener = streams.socketOf(args[0], .tcp_listener) orelse return socketError(th, error.InvalidSocket);
    var timeout: ?u64 = null;
    if (!timeoutNs(th, args[1], &timeout)) return Value.unwind;
    const sock = listener.accept(io, timeout) catch |err| return socketError(th, err);
    return streams.makeSocket(th, sock, .tcp);
}

pub fn tcpShutdownOutput(th: *Thread, args: []const Value) Value {
    return streams.shutdownOutput(th, args[0]) catch |err| socketError(th, err);
}

pub fn tcpLocalPort(th: *Thread, args: []const Value) Value {
    const sock = streams.socketOf(args[0], null) orelse return socketError(th, error.InvalidSocket);
    return Value.fromFixnum(sock.localPort() catch |err| return socketError(th, err));
}

pub fn tcpPeerAddress(th: *Thread, args: []const Value) Value {
    const sock = streams.socketOf(args[0], .tcp) orelse return socketError(th, error.InvalidSocket);
    var buf: [64]u8 = undefined;
    return makeString(th, sock.peerAddress(&buf) catch |err| return socketError(th, err));
}

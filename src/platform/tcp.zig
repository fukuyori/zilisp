//! TCP のソケット。名前を引くのは localhost だけで、libc のない Linux でも使える。
//! すべて非ブロッキングにし、接続と受け付けには期限を、入力には待たない読み方を用意する。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const posix = std.posix;
const windows = builtin.os.tag == .windows;
const linux = builtin.os.tag == .linux;
const os = if (windows) Winsock else posix.system;
const Handle = if (windows) usize else posix.fd_t;

const Winsock = struct {
    const SD_SEND = 1;
    const FIONBIO = 0x8004667e;
    const WSA_FLAG_NO_HANDLE_INHERIT = 0x80;
    const WSA_FLAG_OVERLAPPED = 1;
    const FdSet = extern struct { count: u32 = 1, fd: Handle };
    const Timeval = extern struct { sec: i32, usec: i32 };

    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn WSASocketW(i32, i32, i32, ?*anyopaque, u32, u32) callconv(.winapi) Handle;
    extern "ws2_32" fn ioctlsocket(Handle, u32, *u32) callconv(.winapi) i32;
    extern "ws2_32" fn shutdown(Handle, i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(Handle) callconv(.winapi) i32;
    extern "ws2_32" fn connect(Handle, *const posix.sockaddr, u32) callconv(.winapi) i32;
    extern "ws2_32" fn bind(Handle, *const posix.sockaddr, u32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(Handle, i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(Handle, ?*posix.sockaddr, ?*u32) callconv(.winapi) Handle;
    extern "ws2_32" fn select(i32, ?*FdSet, ?*FdSet, ?*FdSet, ?*const Timeval) callconv(.winapi) i32;
    extern "ws2_32" fn getsockopt(Handle, i32, u32, [*]u8, *u32) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(Handle, i32, u32, [*]const u8, u32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(Handle, *posix.sockaddr, *u32) callconv(.winapi) i32;
    extern "ws2_32" fn getpeername(Handle, *posix.sockaddr, *u32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(Handle, [*]u8, i32, i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(Handle, [*]const u8, i32, i32) callconv(.winapi) i32;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) i32;
    extern "kernel32" fn GetHandleInformation(Handle, *u32) callconv(.winapi) i32;

    // 受け付けた側も待ち受けとは独立して閉じられるよう、ソケットごとに参照を持つ。
    fn startup() !void {
        // WSADATA は 64 ビット版で 408 バイト、32 ビット版で 400 バイト。
        var data: [512]u8 align(8) = undefined;
        if (WSAStartup(0x0202, &data) != 0) return error.SocketError;
    }

    fn poll(fd: Handle, writing: bool, ms: i32) !bool {
        var ready = FdSet{ .fd = fd };
        // 接続が拒否された場合は例外の集合に入る。
        var except = ready;
        const timeout = Timeval{ .sec = @divTrunc(ms, 1000), .usec = @rem(ms, 1000) * 1000 };
        return try checked(select(
            0,
            if (writing) null else &ready,
            if (writing) &ready else null,
            if (writing) &except else null,
            if (ms < 0) null else &timeout,
        )) != 0;
    }
};

const SocketError = error{ Interrupted, WouldBlock, AddressUnavailable, ConnectionRefused, Timeout, SocketError };

fn checkCode(code: i32) SocketError!void {
    if (windows) return switch (code) {
        0 => {},
        10004 => error.Interrupted, // WSAEINTR
        10035, 10036 => error.WouldBlock, // WSAEWOULDBLOCK, WSAEINPROGRESS
        10047, 10049 => error.AddressUnavailable, // WSAEAFNOSUPPORT, WSAEADDRNOTAVAIL
        10060 => error.Timeout, // WSAETIMEDOUT
        10061 => error.ConnectionRefused, // WSAECONNREFUSED
        else => error.SocketError,
    };
    return switch (@as(posix.E, @fromBackingInt(@intCast(code)))) {
        .SUCCESS => {},
        .INTR => error.Interrupted,
        .AGAIN, .INPROGRESS => error.WouldBlock,
        .AFNOSUPPORT, .ADDRNOTAVAIL => error.AddressUnavailable,
        .TIMEDOUT => error.Timeout,
        .CONNREFUSED => error.ConnectionRefused,
        else => error.SocketError,
    };
}

fn checked(rc: anytype) SocketError!usize {
    if (windows) {
        const failed = if (@TypeOf(rc) == Handle) rc == std.math.maxInt(Handle) else rc == -1;
        if (failed) try checkCode(os.WSAGetLastError());
    } else try checkCode(@backingInt(posix.errno(rc)));
    return @intCast(rc);
}

fn resolve(host: []const u8, port: u16) !IpAddress {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(port) };
    return IpAddress.parse(host, port) catch error.InvalidAddress;
}

const Deadline = struct {
    io: Io,
    end: Io.Timestamp,

    fn init(io: Io, timeout_ns: ?u64) ?Deadline {
        const ns = timeout_ns orelse return null;
        return .{ .io = io, .end = Io.Timestamp.now(io, .awake).addDuration(.fromNanoseconds(ns)) };
    }

    // poll の単位はミリ秒。切り上げ、表せない長さは何度かに分けて待つ。
    fn remaining(self: Deadline) i32 {
        const ns = self.end.nanoseconds - Io.Timestamp.now(self.io, .awake).nanoseconds;
        return @intCast(@min(std.math.maxInt(i32), @divTrunc(@max(ns, 0) + 999_999, 1_000_000)));
    }
};

pub const Socket = struct {
    fd: Handle,

    fn create(family: posix.sa_family_t) !Socket {
        if (windows) try os.startup();
        errdefer if (windows) {
            _ = os.WSACleanup();
        };
        const fd = if (windows)
            try checked(os.WSASocketW(family, posix.SOCK.STREAM, 0, null, 0, os.WSA_FLAG_NO_HANDLE_INHERIT | os.WSA_FLAG_OVERLAPPED))
        else
            try checked(os.socket(family, posix.SOCK.STREAM | (if (linux) posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK else 0), 0));
        return configure(@intCast(fd));
    }

    fn configure(fd: Handle) !Socket {
        const s = Socket{ .fd = fd };
        errdefer s.closeHandle();
        if (windows) {
            // accept の返したハンドルも継承させない。
            if (os.SetHandleInformation(fd, 1, 0) == 0) return error.SocketError;
            var on: u32 = 1;
            _ = try checked(os.ioctlsocket(fd, os.FIONBIO, &on));
        } else if (!linux) {
            _ = try checked(os.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)));
            const flags: u32 = @intCast(try checked(os.fcntl(fd, posix.F.GETFL)));
            _ = try checked(os.fcntl(fd, posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true }))));
            try s.enable(posix.SO.NOSIGPIPE);
        }
        return s;
    }

    fn enable(self: Socket, option: u32) !void {
        const on: i32 = 1;
        _ = try checked(os.setsockopt(self.fd, posix.SOL.SOCKET, option, std.mem.asBytes(&on), @sizeOf(i32)));
    }

    fn closeHandle(self: Socket) void {
        if (windows) {
            _ = os.closesocket(self.fd);
        } else _ = os.close(self.fd);
    }

    pub fn close(self: Socket) void {
        self.closeHandle();
        if (windows) _ = os.WSACleanup();
    }

    fn poll(self: Socket, writing: bool, ms: i32) !bool {
        if (windows) return os.poll(self.fd, writing, ms);
        var p = posix.pollfd{ .fd = self.fd, .events = if (writing) posix.POLL.OUT else posix.POLL.IN, .revents = 0 };
        return try checked(os.poll(@ptrCast(&p), 1, ms)) != 0;
    }

    fn waitReady(self: Socket, writing: bool, deadline: ?Deadline) !void {
        while (true) {
            const ms = if (deadline) |d| d.remaining() else -1;
            if (self.poll(writing, ms) catch |err| switch (err) {
                error.Interrupted => false,
                else => return err,
            }) return;
            if (deadline) |d| if (d.remaining() == 0) return error.Timeout;
        }
    }

    pub fn connect(io: Io, host: []const u8, port: u16, timeout_ns: ?u64) !Socket {
        const ip = try resolve(host, port);
        const s = try create(Io.Threaded.posixAddressFamily(&ip));
        errdefer s.close();
        var address: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(&ip, &address);
        const deadline = Deadline.init(io, timeout_ns);
        _ = checked(os.connect(s.fd, &address.any, len)) catch |err| switch (err) {
            error.Interrupted, error.WouldBlock => {
                try s.waitReady(true, deadline);
                // 書き込み可能になっても接続に成功したとは限らない。
                var code: i32 = undefined;
                var size: posix.socklen_t = @sizeOf(i32);
                _ = try checked(os.getsockopt(s.fd, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&code), &size));
                try checkCode(code);
                return s;
            },
            else => return err,
        };
        return s;
    }

    pub fn listen(host: []const u8, port: u16, backlog: u16, reuse: bool) !Socket {
        const ip = try resolve(host, port);
        const s = try create(Io.Threaded.posixAddressFamily(&ip));
        errdefer s.close();
        if (reuse) try s.enable(posix.SO.REUSEADDR);
        var address: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(&ip, &address);
        _ = try checked(os.bind(s.fd, &address.any, len));
        _ = try checked(os.listen(s.fd, backlog));
        return s;
    }

    pub fn accept(self: Socket, io: Io, timeout_ns: ?u64) !Socket {
        const deadline = Deadline.init(io, timeout_ns);
        if (windows) try os.startup();
        errdefer if (windows) {
            _ = os.WSACleanup();
        };
        while (true) {
            const rc = if (linux)
                os.accept4(self.fd, null, null, posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK)
            else
                os.accept(self.fd, null, null);
            const fd = checked(rc) catch |err| switch (err) {
                error.Interrupted, error.WouldBlock => {
                    if (deadline) |d| if (d.remaining() == 0) return error.Timeout;
                    try self.waitReady(false, deadline);
                    continue;
                },
                else => return err,
            };
            return configure(@intCast(fd));
        }
    }

    pub fn localPort(self: Socket) !u16 {
        var address: Io.Threaded.PosixAddress = undefined;
        var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
        _ = try checked(os.getsockname(self.fd, &address.any, &len));
        return Io.Threaded.addressFromPosix(&address).getPort();
    }

    pub fn peerAddress(self: Socket, buf: []u8) ![]const u8 {
        var address: Io.Threaded.PosixAddress = undefined;
        var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
        _ = try checked(os.getpeername(self.fd, &address.any, &len));
        return switch (Io.Threaded.addressFromPosix(&address)) {
            .ip4 => |a| try std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
            .ip6 => |a| try std.fmt.bufPrint(buf, "{f}", .{Io.net.Ip6Address.Unresolved{ .bytes = a.bytes, .interface_name = null }}),
        };
    }

    pub fn shutdownOutput(self: Socket) !void {
        _ = try checked(os.shutdown(self.fd, if (windows) os.SD_SEND else posix.SHUT.WR));
    }

    /// null は今は読めない、0 は相手が送信を終えた。
    pub fn receive(self: Socket, buf: []u8, wait: bool) !?usize {
        std.debug.assert(buf.len != 0);
        while (true) {
            const rc = if (windows)
                os.recv(self.fd, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(i32))), 0)
            else
                os.recvfrom(self.fd, buf.ptr, buf.len, 0, null, null);
            return checked(rc) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => {
                    if (!wait) return null;
                    try self.waitReady(false, null);
                    continue;
                },
                else => return err,
            };
        }
    }

    pub fn send(self: Socket, bytes: []const u8) !usize {
        std.debug.assert(bytes.len != 0);
        while (true) {
            const rc = if (windows)
                os.send(self.fd, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(i32))), 0)
            else
                os.sendto(self.fd, bytes.ptr, bytes.len, if (linux) posix.MSG.NOSIGNAL else 0, null, 0);
            const n = checked(rc) catch |err| switch (err) {
                error.Interrupted => continue,
                error.WouldBlock => {
                    try self.waitReady(true, null);
                    continue;
                },
                else => return err,
            };
            if (n == 0) return error.SocketError;
            return n;
        }
    }
};

fn expectNotInherited(s: Socket) !void {
    if (windows) {
        var flags: u32 = undefined;
        try std.testing.expect(os.GetHandleInformation(s.fd, &flags) != 0);
        try std.testing.expect(flags & 1 == 0);
    } else {
        const flags = try checked(os.fcntl(s.fd, posix.F.GETFD, @as(usize, 0)));
        try std.testing.expect(flags & posix.FD_CLOEXEC != 0);
    }
}

test "TCP: 同じプロセスで待ち受け、接続、受け付けと読み書き" {
    const t = std.testing;
    const listener = try Socket.listen("127.0.0.1", 0, 4, true);
    defer listener.close();
    const port = try listener.localPort();
    try t.expect(port != 0);
    try t.expectError(error.Timeout, listener.accept(t.io, 0));
    try t.expectError(error.Timeout, listener.accept(t.io, 1_000_000));
    const client = try Socket.connect(t.io, "LOCALHOST", port, null);
    defer client.close();
    const server = try listener.accept(t.io, 10 * std.time.ns_per_s);
    defer server.close();
    try expectNotInherited(listener);
    try expectNotInherited(client);
    try expectNotInherited(server);
    var buf: [64]u8 = undefined;
    try t.expectEqual(port, try server.localPort());
    try t.expectEqualStrings("127.0.0.1", try server.peerAddress(&buf));
    try t.expectEqual(null, try server.receive(&buf, false));
    try t.expectEqual(1, try client.send("a"));
    try t.expectEqual(1, (try server.receive(&buf, true)).?);
    try t.expectEqual('a', buf[0]);
    try client.shutdownOutput();
    try t.expectEqual(0, (try server.receive(&buf, true)).?);
    // EOF を受け取った側は引き続き応答を送れる。
    try t.expectEqual(1, try server.send("b"));
    try t.expectEqual(1, (try client.receive(&buf, true)).?);
    try t.expectEqual('b', buf[0]);
    try server.shutdownOutput();
    try t.expectEqual(0, (try client.receive(&buf, true)).?);
}

test "TCP: 待ち受けていないポートへの接続の拒否" {
    const port = blk: {
        const bound = try Socket.create(posix.AF.INET);
        defer bound.close();
        var address: Io.Threaded.PosixAddress = undefined;
        const len = Io.Threaded.addressToPosix(&.{ .ip4 = .loopback(0) }, &address);
        _ = try checked(os.bind(bound.fd, &address.any, len));
        break :blk try bound.localPort();
    };
    // close から接続までの間に別のプロセスがこのポートを使う可能性がある。
    try std.testing.expectError(error.ConnectionRefused, Socket.connect(std.testing.io, "127.0.0.1", port, 30 * std.time.ns_per_s));
}

test "TCP: 数値の IPv6 と不正なホスト" {
    const t = std.testing;
    const ip = try resolve("::1", 42);
    try t.expect(ip.ip6.isLoopBack());
    try t.expectEqual(42, ip.getPort());
    try t.expectError(error.InvalidAddress, resolve("127.0.0.300", 42));
}

test "TCP: IPv6 が有効ならループバックで接続する" {
    const t = std.testing;
    const listener = Socket.listen("::1", 0, 1, false) catch |err| switch (err) {
        error.AddressUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer listener.close();
    const client = try Socket.connect(t.io, "::1", try listener.localPort(), 10 * std.time.ns_per_s);
    defer client.close();
    const server = try listener.accept(t.io, 10 * std.time.ns_per_s);
    defer server.close();
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("::1", try server.peerAddress(&buf));
}

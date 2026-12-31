//! Git Bash が渡すパイプは非同期で開かれていることがある。
//! Io.Threaded が入出力の完了を待つように、実際のモードを Io.File に反映する。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const windows = std.os.windows;

fn withMode(file: Io.File) Io.File {
    if (builtin.os.tag != .windows) return file;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var mode: windows.FILE.MODE = undefined;
    if (windows.ntdll.NtQueryInformationFile(file.handle, &status, &mode, @sizeOf(windows.FILE.MODE), .Mode) != .SUCCESS)
        return file;
    var result = file;
    if (mode.IO == .ASYNCHRONOUS) result.flags.nonblocking = true;
    return result;
}

// ストリームの読み書きのたびに問い合わせず、ハンドルが変わったら調べ直す。
threadlocal var input: ?Io.File = null;
threadlocal var err_output: ?Io.File = null;

fn cached(file: Io.File, slot: *?Io.File) Io.File {
    if (builtin.os.tag != .windows) return file;
    if (slot.*) |prev| if (prev.handle == file.handle) return prev;
    slot.* = withMode(file);
    return slot.*.?;
}

pub fn stdin() Io.File {
    return cached(.stdin(), &input);
}

pub fn stdout() Io.File {
    return withMode(.stdout());
}

pub fn stderr() Io.File {
    return cached(.stderr(), &err_output);
}

const testing = std.testing;

fn readPipe(file: Io.File, bytes: []u8, delay: bool) anyerror!void {
    if (delay) try testing.io.sleep(.fromMilliseconds(50), .awake);
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = try file.readStreaming(testing.io, &.{bytes[pos..][0..@min(4096, bytes.len - pos)]});
        if (n == 0) return error.EndOfStream;
        pos += n;
    }
}

fn writePipe(file: Io.File, bytes: []const u8, delay: bool) anyerror!void {
    if (delay) try testing.io.sleep(.fromMilliseconds(50), .awake);
    try file.writeStreamingAll(testing.io, bytes);
}

fn testPipe(delay_read: bool) !void {
    // NtCreateNamedPipeFile で同期ビットを立てない（FILE_FLAG_OVERLAPPED 相当）。
    const handles = try testing.io_instance.windowsCreatePipe(.{
        .inbound = true,
        .quota = 4096,
        .server = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
        .client = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
    });
    defer windows.CloseHandle(handles[0]);
    defer windows.CloseHandle(handles[1]);
    const reader = withMode(.{ .handle = handles[0], .flags = .{ .nonblocking = false } });
    const writer = withMode(.{ .handle = handles[1], .flags = .{ .nonblocking = false } });
    try testing.expect(reader.flags.nonblocking);
    try testing.expect(writer.flags.nonblocking);

    const sent = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(sent);
    const received = try testing.allocator.alloc(u8, sent.len);
    defer testing.allocator.free(received);
    var prng = std.Random.DefaultPrng.init(4044);
    prng.random().bytes(sent);

    // 片方が失敗したときや時間切れのときは、待っている側も取り消す。
    const Result = union(enum) { read: anyerror!void, write: anyerror!void, timeout: Io.Cancelable!void };
    var results: [3]Result = undefined;
    var pending = Io.Select(Result).init(testing.io, &results);
    defer pending.cancelDiscard();
    try pending.concurrent(.timeout, Io.sleep, .{ testing.io, .fromSeconds(10), .awake });
    try pending.concurrent(.read, readPipe, .{ reader, received, delay_read });
    try pending.concurrent(.write, writePipe, .{ writer, sent, !delay_read });
    for (0..2) |_| switch (try pending.await()) {
        .read, .write => |result| try result,
        .timeout => return error.Timeout,
    };
    try testing.expectEqualSlices(u8, sent, received);
}

test "非同期パイプ：読み手が遅れても 1 MiB を書き切る" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try testPipe(true);
}

test "非同期パイプ：書き手が遅れても 1 MiB を読み切る" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try testPipe(false);
}

test "同期パイプ：nonblocking は false のまま" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const handles = try testing.io_instance.windowsCreatePipe(.{
        .inbound = true,
        .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
    });
    defer windows.CloseHandle(handles[0]);
    defer windows.CloseHandle(handles[1]);
    for (handles) |handle| {
        const file = withMode(.{ .handle = handle, .flags = .{ .nonblocking = false } });
        try testing.expect(!file.flags.nonblocking);
    }
}

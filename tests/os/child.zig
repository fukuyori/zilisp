//! run-program の言語試験用。標準入出力はバッファリングせず、改行も補わない。
const std = @import("std");
const File = std.Io.File;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return 1;
    const mode = args[1];
    const out = File.stdout();
    const err = File.stderr();
    if (std.mem.eql(u8, mode, "argv0")) {
        try out.writeStreamingAll(io, args[0]);
    } else if (std.mem.eql(u8, mode, "args")) {
        for (args[2..]) |arg| {
            try out.writeStreamingAll(io, arg);
            try out.writeStreamingAll(io, "|");
        }
        return 7;
    } else if (std.mem.eql(u8, mode, "env")) {
        for (args[2..]) |key| {
            try out.writeStreamingAll(io, init.environ_map.get(key) orelse "-");
            try out.writeStreamingAll(io, "|");
        }
    } else if (std.mem.eql(u8, mode, "cwd")) {
        std.Io.Dir.cwd().access(io, "ffi/calls.c", .{}) catch return 2;
    } else if (std.mem.eql(u8, mode, "echo")) {
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = File.stdin().readStreaming(io, &.{&buf}) catch |e| switch (e) {
                error.EndOfStream => break,
                else => return e,
            };
            if (n == 0) break;
            try out.writeStreamingAll(io, buf[0..n]);
        }
    } else if (std.mem.eql(u8, mode, "merge")) {
        try out.writeStreamingAll(io, "A");
        try err.writeStreamingAll(io, "B");
        try out.writeStreamingAll(io, "C");
    } else if (std.mem.eql(u8, mode, "flood")) {
        // 入力は読まない。親が片方の出力だけを先に読み切ろうとしても詰まる量を書く。
        const xs: [4096]u8 = @splat('X');
        const ys: [4096]u8 = @splat('Y');
        for (0..256) |_| {
            try out.writeStreamingAll(io, &xs);
            try err.writeStreamingAll(io, &ys);
        }
    } else if (std.mem.eql(u8, mode, "wait")) {
        try io.sleep(.fromMilliseconds(10000), .awake);
    } else if (std.mem.eql(u8, mode, "invalid")) {
        try out.writeStreamingAll(io, "\xff");
    } else {
        return 1;
    }
    return 0;
}

const std = @import("std");
const Io = std.Io;

fn parseVersion(stdout: []const u8) ?[]const u8 {
    var fields = std.mem.tokenizeAny(u8, std.mem.trim(u8, stdout, " \t\r\n"), " \t");
    if (!std.mem.eql(u8, fields.next() orelse return null, "SBCL")) return null;
    const version = fields.next() orelse return null;
    // 配布元や開発版の接尾辞は残し、パスや追加の出力は載せない。
    if (std.mem.findNone(u8, version, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+_") != null) return null;
    var parts = std.mem.splitScalar(u8, version, '.');
    for (0..3) |i| {
        const part = parts.next() orelse return null;
        const digits = std.mem.findNone(u8, part, "0123456789") orelse part.len;
        if (digits == 0 or (i < 2 and digits != part.len)) return null;
    }
    return version;
}

pub fn sbclVersion(arena: std.mem.Allocator, io: Io, exe: []const u8) ?[]const u8 {
    const r = std.process.run(arena, io, .{
        .argv = &.{ exe, "--version" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| {
        std.debug.print("SBCL の版を取得できません。--version の実行に失敗しました（{t}）。-Dsbcl の指定を確認してください。\n", .{err});
        return null;
    };
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("SBCL の版を取得できません。--version が正常に終了しませんでした。\n", .{});
        return null;
    }
    return parseVersion(r.stdout) orelse {
        std.debug.print("SBCL の版を取得できません。--version の出力に「SBCL 版番号」がありません。\n", .{});
        return null;
    };
}

test "SBCL --version から版だけを取り出す" {
    try std.testing.expectEqualStrings("2.6.11", parseVersion("SBCL 2.6.11\r\n").?);
    try std.testing.expectEqualStrings("2.6.11-1.debian", parseVersion("SBCL 2.6.11-1.debian\n").?);
    for ([_][]const u8{ "", "SBCL", "SBCL unknown", "Lisp 2.6.11", "SBCL 2.6.11/path" }) |bad| {
        try std.testing.expect(parseVersion(bad) == null);
    }
}

pub fn candidates(comptime Block: type, arena: std.mem.Allocator, io: Io, samples: []const u8) ![]Block {
    const cwd = Io.Dir.cwd();
    const classify = try cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ samples, "classify.tsv" }), arena, .limited(16 * 1024 * 1024));
    var rows = std.mem.splitScalar(u8, classify, '\n');
    _ = rows.next(); // 見出し

    var blocks: std.ArrayList(Block) = .empty;
    while (rows.next()) |row_raw| {
        const row = std.mem.trimEnd(u8, row_raw, "\r");
        if (row.len == 0) continue;
        var cols = std.mem.splitScalar(u8, row, '\t');
        const seq = cols.next() orelse continue;
        const id = cols.next() orelse continue;
        _ = cols.next(); // status
        const candidate = cols.next() orelse continue;
        if (!std.mem.eql(u8, candidate, "A")) continue;
        try blocks.append(arena, .{ .seq = seq, .id = id });
    }
    return blocks.items;
}

pub fn parallel(init: std.process.Init, total: usize, env: []const u8, shared: anytype, comptime worker: fn (@TypeOf(shared)) void) !void {
    const arena = init.arena.allocator();
    // 並列の数：環境変数か、論理プロセッサの数の半分。ブロックの数より多くはしない
    var jobs: usize = @min(8, @max(1, (std.Thread.getCpuCount() catch 2) / 2));
    if (init.environ_map.get(env)) |text| {
        jobs = std.fmt.parseInt(usize, std.mem.trim(u8, text, " \t\r\n"), 10) catch 0;
        if (jobs == 0) {
            return error.InvalidJobs;
        }
    }
    jobs = @max(1, @min(jobs, @max(total, 1)));
    // 自分のスレッドも 1 つ分として働く。スレッドを作れなければ、作れた分だけで続ける
    const threads = try arena.alloc(std.Thread, jobs - 1);
    var started: usize = 0;
    for (threads) |*t| {
        t.* = std.Thread.spawn(.{}, worker, .{shared}) catch break;
        started += 1;
    }
    worker(shared);
    for (threads[0..started]) |t| t.join();
}

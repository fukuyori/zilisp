//! zig build chain-check [-Dsbcl=...]。並列数は ZILISP_CHAIN_CHECK_JOBS で指定できる。
const std = @import("std");
const curriculum = @import("curriculum");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const eql = std.mem.eql;

const Block = struct { seq: Str, id: Str };
const Chapter = struct {
    blocks: std.ArrayList(Block) = .empty,
    results: [2]Result = .{ .{}, .{} },
};
const Result = struct {
    forms: std.StringHashMapUnmanaged(Str) = .empty,
    skips: std.StringHashMapUnmanaged(Skip) = .empty,
    failed: ?anyerror = null,
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
};
const Skip = struct { form: Str, reason: Str };
const Shared = struct {
    io: Io,
    exe: [2]Str,
    samples: Str,
    work: Str,
    chapters: []Chapter,
    next: std.atomic.Value(usize) = .init(0),
};

fn chapterName(id: Str) ?Str {
    const name = id[0 .. std.mem.findScalar(u8, id, '#') orelse id.len];
    const digits = name[(std.mem.find(u8, name, "Level ") orelse return null) + 6 ..];
    const level = std.fmt.parseInt(usize, digits[0 .. std.mem.findNone(u8, digits, "0123456789") orelse digits.len], 10) catch return null;
    return if (level >= 1 and level <= 21) name else null;
}

fn worker(s: *Shared) void {
    while (true) {
        const i = s.next.fetchAdd(1, .monotonic);
        if (i >= s.chapters.len * 2) return;
        const ch = &s.chapters[i / 2];
        const result = &ch.results[i % 2];
        engine(s, s.exe[i % 2], ch.blocks.items, result) catch |err| {
            result.failed = err;
        };
    }
}

const Run = struct { stdout: Str, reason: Str };

// process.run は時間切れのとき途中までの出力を返さない。最後の @@ 行が必要なので自分で読む。
fn run(a: Allocator, io: Io, dir: Str, exe: Str, driver: Str) !Run {
    var child = try std.process.spawn(io, .{
        .argv = &.{ exe, "--script", driver },
        .cwd = .{ .path = dir },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var storage: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(a, io, storage.toStreams(), &.{child.stdout.?});
    defer reader.deinit();
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(12), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    const out = reader.reader(0);
    while (reader.fill(4096, deadline)) |_| {
        if (out.buffered().len >= 8_000_000) return .{ .stdout = try a.dupe(u8, out.buffered()), .reason = "output-limit" };
    } else |err| switch (err) {
        error.Timeout => return .{ .stdout = try a.dupe(u8, out.buffered()), .reason = "timeout" },
        error.EndOfStream => {},
        else => return err,
    }
    try reader.checkAnyError();
    const reason = switch (try child.wait(io)) {
        .exited => |code| try std.fmt.allocPrint(a, "exit {d}", .{code}),
        else => "terminated",
    };
    return .{ .stdout = try reader.toOwnedSlice(0), .reason = reason };
}

fn attempt(a: Allocator, s: *Shared, exe: Str, blocks: []const Block, result: *Result) !Run {
    var nonce: [16]u8 = undefined;
    s.io.random(&nonce);
    const dir = try std.fs.path.join(a, &.{ s.work, &std.fmt.bytesToHex(nonce, .lower) });
    try Io.Dir.cwd().createDir(s.io, dir, .default_dir);
    defer Io.Dir.cwd().deleteTree(s.io, dir) catch |err| std.debug.print("chain-check: {s} の削除に失敗 ({t})\n", .{ dir, err });
    const path = try std.fs.path.join(a, &.{ dir, "zz-driver.lisp" });
    var script: Io.Writer.Allocating = .init(a);
    try script.writer.writeAll(@embedFile("driver.lisp"));
    for (blocks) |b| {
        if (result.skips.contains(b.seq)) continue;
        try script.writer.print("\n(zz-run \"{s}\" \"{s}/blocks/{s}.lisp\")", .{ b.seq, s.samples, b.seq });
    }
    try script.writer.writeAll("\n(format t \"~&@@END 0~%\")\n");
    try Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = script.written() });
    return run(a, s.io, dir, exe, path);
}

const Header = struct { key: Str, seq: Str, form: Str };
fn header(line: Str) ?Header {
    if (!std.mem.startsWith(u8, line, "@@")) return null;
    const tail = line[2..];
    const space = std.mem.findScalar(u8, tail, ' ') orelse return null;
    const seq = tail[0..space];
    if (seq.len == 0 or (!eql(u8, seq, "END") and std.mem.findNone(u8, seq, "0123456789") != null)) return null;
    const rest = tail[space + 1 ..];
    const n = std.mem.findNone(u8, rest, "0123456789") orelse rest.len;
    if (n == 0) return null;
    return .{ .key = tail[0 .. space + 1 + n], .seq = seq, .form = rest[0..n] };
}

// 途中で終わった試行の結果は捨て、処理系ごとに章の先頭からやり直す。
fn engine(s: *Shared, exe: Str, blocks: []const Block, result: *Result) !void {
    const keep = result.arena.allocator();
    while (true) {
        var tmp: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer tmp.deinit();
        const a = tmp.allocator();
        const r = try attempt(a, s, exe, blocks, result);
        const stdout = try std.mem.replaceOwned(u8, a, r.stdout, "\r", "");
        var lines = std.mem.splitScalar(u8, stdout, '\n');
        var last: ?Header = null;
        var start: usize = 0;
        const complete = std.mem.endsWith(u8, std.mem.trimEnd(u8, stdout, "\n"), "@@END 0");
        while (lines.next()) |line| {
            const h = header(line) orelse continue;
            const offset = @intFromPtr(line.ptr) - @intFromPtr(stdout.ptr);
            if (complete) {
                if (last) |prev| try result.forms.put(keep, try keep.dupe(u8, prev.key), try keep.dupe(u8, stdout[start..offset]));
                if (eql(u8, h.key, "END 0")) return;
            }
            last = h;
            start = offset + 2 + h.key.len;
        }
        const h = last orelse return error.NoFormMarker;
        if (result.skips.contains(h.seq)) return error.RepeatedSkip;
        for (blocks) |b| {
            if (eql(u8, b.seq, h.seq)) {
                try result.skips.put(keep, b.seq, .{ .form = try keep.dupe(u8, h.form), .reason = try keep.dupe(u8, r.reason) });
                break;
            }
        } else return error.UnknownBlock;
    }
}

fn normalize(a: Allocator, raw: Str) !Str {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '{') {
            const tail = raw[i + 1 ..];
            const n = std.mem.findNone(u8, tail, "0123456789ABCDEFabcdefx") orelse tail.len;
            if (n > 0 and n < tail.len and tail[n] == '}') {
                if (std.mem.endsWith(u8, buf.items, " ")) _ = buf.pop();
                try buf.appendSlice(a, " {}");
                i += n + 2;
                continue;
            }
        }
        try buf.append(a, raw[i]);
        i += 1;
    }
    return std.mem.trim(u8, try std.mem.replaceOwned(u8, a, buf.items, "COMMON-LISP-USER::", ""), " \t\n\r");
}

const Outcome = enum { same, zerr, serr, both, diff };
const exclusions = [_]struct { seq: Str, reason: Str }{
    .{ .seq = "00581", .reason = "sb-mop を使用" },
    .{ .seq = "00589", .reason = "sb-mop を使用" },
};
fn exempt(seq: Str) bool {
    for (exclusions) |e| if (eql(u8, e.seq, seq)) return true;
    return false;
}
fn errorType(raw: Str) ?Str {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        for ([_]Str{ "!! ", " READ-ERROR " }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
        }
    }
    return null;
}
const Form = struct {
    value: Str,
    kind: ?Str,

    fn init(a: Allocator, raw: Str) !Form {
        // READ-ERROR の先頭の空白は、正規化で取り除く前に判定する。
        if (errorType(raw)) |kind| return .{ .value = "", .kind = kind };
        return .{ .value = try normalize(a, raw), .kind = null };
    }

    fn compare(z: Form, sb: Form) Outcome {
        if (z.kind != null) return if (sb.kind != null) .both else .zerr;
        if (sb.kind != null) return .serr;
        return if (eql(u8, z.value, sb.value)) .same else .diff;
    }

    // 標準出力・エラー本文・長い値をレポートに転記しない。
    fn detail(self: Form) Str {
        if (self.kind) |kind| return short(kind);
        const pos = std.mem.findLast(u8, self.value, "=> ") orelse return "";
        return short(self.value[pos + 3 ..]);
    }
};

fn short(value: Str) Str {
    if (value.len > 48 or std.mem.findAny(u8, value, "\t\n\r\"") != null or !std.unicode.utf8ValidateSlice(value)) return "...";
    return value;
}
fn report(a: Allocator, io: Io, chapters: []Chapter, path: Str, version: Str) !u8 {
    var tsv: Io.Writer.Allocating = .init(a);
    try tsv.writer.writeAll("seq\tform\toutcome\tzilisp\tsbcl\texempt\n");
    var counts: [5]usize = @splat(0);
    var skips: [2]usize = @splat(0);
    var total: usize = 0;
    var failures: usize = 0;
    for (chapters) |*ch| {
        const z = &ch.results[0];
        const sb = &ch.results[1];
        for (ch.blocks.items) |b| {
            for (&ch.results, 0..) |*r, i| {
                if (r.skips.get(b.seq)) |skip| {
                    skips[i] += 1;
                    try tsv.writer.print("{s}\t{s}\tskip\t{s}\t{s}\t\n", .{ b.seq, skip.form, if (i == 0) skip.reason else "", if (i == 1) skip.reason else "" });
                }
            }
            var n: usize = 0;
            while (true) : (n += 1) {
                var buf: [64]u8 = undefined;
                const key = try std.fmt.bufPrint(&buf, "{s} {d}", .{ b.seq, n });
                const zv = z.forms.get(key) orelse break;
                const sv = sb.forms.get(key) orelse break;
                const left = try Form.init(a, zv);
                const right = try Form.init(a, sv);
                const outcome = left.compare(right);
                counts[@backingInt(outcome)] += 1;
                total += 1;
                const excluded = outcome == .zerr and exempt(b.seq);
                if (outcome == .zerr and !excluded) failures += 1;
                try tsv.writer.print("{s}\t{d}\t{t}\t{s}\t{s}\t{s}\n", .{ b.seq, n, outcome, left.detail(), right.detail(), if (excluded) "yes" else "" });
            }
        }
    }
    var md: Io.Writer.Allocating = .init(a);
    const w = &md.writer;
    try w.print("# 章ごとの実行結果（zig build chain-check で自動生成）\n\nLevel 1〜21 の候補 A を、章ごとに Zilisp と SBCL {s} で続けて実行し、両方で記録できたフォームの多値と標準出力を比較した。エラーは処理系別に型を記録する。\n\n| 結果 | 意味 | フォーム数 |\n|---|---|---:|\n", .{version});
    const labels = [_]Str{ "一致", "Zilisp だけエラー", "SBCL だけエラー", "両方エラー", "値または標準出力の違い（時刻などを含む）" };
    for (std.meta.fieldNames(Outcome), labels, counts) |name, label, count| try w.print("| {s} | {s} | {d} |\n", .{ name, label, count });
    try w.print("| 計 | | {d} |\n\n途中終了などで除いたブロックは Zilisp {d} 件、SBCL {d} 件。番号と理由は同じディレクトリの chain-check.tsv に記載。\n\n## 失敗判定の対象外（集計には含む）\n\n", .{ total, skips[0], skips[1] });
    for (exclusions) |e| try w.print("- {s}　{s}\n", .{ e.seq, e.reason });
    try w.print("\n対象外を除いた Zilisp だけのエラーは {d} 件。\n", .{failures});
    const dir = std.fs.path.dirname(path) orelse ".";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "chain-check.tsv" }), .data = tsv.written() });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = md.written() });
    std.debug.print("chain-check: forms {d}, same {d}, zerr {d}, serr {d}, both {d}, diff {d}, skipZ {d}, skipS {d}, failures {d}\n", .{ total, counts[0], counts[1], counts[2], counts[3], counts[4], skips[0], skips[1], failures });
    return if (failures == 0) 0 else 1;
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 6) {
        std.debug.print("usage: chain-check <zilisp-exe> <sbcl-exe> <samples-dir> <work-dir> <report.md>\n", .{});
        return 2;
    }
    const blocks = curriculum.candidates(Block, a, io, args[3]) catch |err| {
        std.debug.print("chain-check: {s}/classify.tsv を読み込めません。extract-samples の出力を確認してください ({t})\n", .{ args[3], err });
        return 2;
    };
    var map: std.StringArrayHashMapUnmanaged(Chapter) = .empty;
    for (blocks) |b| {
        const name = chapterName(b.id) orelse continue;
        if (b.seq.len == 0 or std.mem.findNone(u8, b.seq, "0123456789") != null) return error.InvalidBlockNumber;
        const file = try std.fmt.allocPrint(a, "{s}/blocks/{s}.lisp", .{ args[3], b.seq });
        Io.Dir.cwd().access(io, file, .{}) catch |err| {
            std.debug.print("chain-check: 教材 {s} が読めません ({t})\n", .{ file, err });
            return 2;
        };
        const entry = try map.getOrPut(a, name);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        try entry.value_ptr.blocks.append(a, b);
    }
    if (map.count() == 0) {
        std.debug.print("chain-check: Level 1〜21 の候補 A がありません\n", .{});
        return 2;
    }
    const samples = try Io.Dir.cwd().realPathFileAlloc(io, args[3], a);
    std.mem.replaceScalar(u8, samples, '\\', '/');
    try Io.Dir.cwd().createDirPath(io, args[4]);
    var shared: Shared = .{
        .io = io,
        .exe = .{ try Io.Dir.cwd().realPathFileAlloc(io, args[1], a), args[2] },
        .samples = samples,
        .work = try Io.Dir.cwd().realPathFileAlloc(io, args[4], a),
        .chapters = map.values(),
    };
    defer for (shared.chapters) |*ch| {
        for (&ch.results) |*r| r.arena.deinit();
    };
    const version = curriculum.sbclVersion(a, io, shared.exe[1]) orelse return 2;
    curriculum.parallel(init, shared.chapters.len * 2, "ZILISP_CHAIN_CHECK_JOBS", &shared, worker) catch |err| {
        if (err != error.InvalidJobs) return err;
        std.debug.print("chain-check: ZILISP_CHAIN_CHECK_JOBS は 1 以上の数にしてください\n", .{});
        return 2;
    };
    for (shared.chapters) |ch| {
        for (ch.results, 0..) |r, i| {
            if (r.failed) |err| {
                std.debug.print("chain-check: {s} ({s}) でブロック {s} からの実行に失敗 ({t})。{s}\n", .{ if (i == 0) "Zilisp" else "SBCL", shared.exe[i], ch.blocks.items[0].seq, err, if (i == 1) "-Dsbcl=実行ファイルのパス を確認してください" else "" });
                return 2;
            }
        }
    }
    return report(a, io, shared.chapters, args[5], version);
}

test "Level 1 から 21 の章だけを選ぶ" {
    try std.testing.expectEqualStrings("03-Level 1.md", chapterName("03-Level 1.md#L99").?);
    try std.testing.expect(chapterName("Level 21.md") != null);
    try std.testing.expect(chapterName("Level 22.md") == null);
    try std.testing.expect(chapterName("Level 0.md") == null);
    try std.testing.expect(chapterName("intro#Level 3") == null);
}

test "多値と標準出力を比較し、アドレスとパッケージ名をならす" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = try Form.init(a, "\nprinted\n=> (COMMON-LISP-USER::X{0xFA} 2)\n");
    try std.testing.expectEqual(Outcome.same, z.compare(try Form.init(a, "printed\n=> (X {bc} 2)")));
    try std.testing.expectEqual(Outcome.diff, z.compare(try Form.init(a, "=> (X {bc} 2)")));
    try std.testing.expectEqual(Outcome.diff, z.compare(try Form.init(a, "printed\n=> (X {bc})")));
    try std.testing.expectEqualStrings("(X {} 2)", z.detail());
    try std.testing.expectEqualStrings("...", (try Form.init(a, "=> (\"text\")")).detail());
}

test "読み取りエラーと実行エラーの型を残す" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = "@@00581 0 READ-ERROR SIMPLE-READER-ERROR";
    const h = header(line).?;
    try std.testing.expectEqualStrings("00581 0", h.key);
    const z = try Form.init(a, line[2 + h.key.len ..]);
    const sb = try Form.init(a, "\n!! TYPE-ERROR\n!m detail\n");
    const ok = try Form.init(a, "=> NIL");
    try std.testing.expectEqualStrings("SIMPLE-READER-ERROR", z.detail());
    try std.testing.expectEqualStrings("TYPE-ERROR", sb.detail());
    try std.testing.expectEqual(Outcome.both, z.compare(sb));
    try std.testing.expectEqual(Outcome.zerr, z.compare(ok));
    try std.testing.expectEqual(Outcome.serr, ok.compare(sb));
    try std.testing.expect(exempt(h.seq) and exempt("00589") and !exempt("00590"));
}

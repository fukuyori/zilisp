//! ソースの実行・式の評価・REPL（Phase 08）。
//!   zilisp FILE / zilisp --script FILE   FILE のフォームを順に読んで評価する。エラーで止まり、終了コード 1
//!   zilisp --eval TEXT                   TEXT のフォームを順に評価する（結果は印字しない。SBCL の --eval と同じ）
//!   zilisp --load FILE                   FILE を評価してから REPL を始める
//!   zilisp                               REPL
//! フォームは1つ読むごとに評価する（CL の load と同じ順序。後で in-package などが読み方を変えるため）。

const std = @import("std");
const Io = std.Io;
const std_handles = @import("../support/std_handles.zig");
const reader = @import("../reader/reader.zig");
const vb = @import("../reader/value_builder.zig");
const printer = @import("../printer/printer.zig");
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const Value = @import("../values/value.zig").Value;
const eval_mod = @import("../compiler/eval.zig");
const Options = @import("args.zig").Options;
const read_command = @import("read_command.zig");
const streams = @import("../primitives/streams.zig");

pub const Result = enum { ok, failed };

pub const Session = struct {
    rt: *Runtime,
    th: *Thread,
    options: Options,
    /// ファイルをスクリプトとして実行している（標準入力の終わりなどで、エラーを表示せずに終える。Phase 23）
    script: bool = false,
    debug: ?*DebugLoop = null,

    pub fn create(gpa: std.mem.Allocator, io: ?Io, options: Options, out: *Io.Writer) error{OutOfMemory}!Session {
        const rt = try Runtime.create(gpa);
        errdefer rt.destroy();
        rt.io = io;
        rt.script_args = options.script_args;
        const th = try Thread.create(rt, out, .{});
        rt.heap.stress = options.gc_stress;
        return .{ .rt = rt, .th = th, .options = options };
    }

    pub fn destroy(s: *Session, stderr: *Io.Writer) void {
        if (s.options.gc_stats) read_command.printGcStats(s.rt, stderr) catch {};
        s.th.destroy();
        s.rt.destroy();
    }
};

const LoadResult = enum { ok, failed, incomplete, unwind };

const DebugLoop = struct {
    session: *Session,
    gpa: std.mem.Allocator,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    level: u32 = 0,
    restarts: Value = Value.nil,
    write_failed: bool = false,

    fn stop(context: *anyopaque, restarts: Value) Value {
        const d: *DebugLoop = @ptrCast(@alignCast(context));
        const th = d.session.th;
        const root = th.rt.roots.register(restarts) catch return th.outOfMemory();
        defer _ = th.rt.roots.unregister(root);
        const saved = d.restarts;
        d.restarts = restarts;
        d.level += 1;
        defer {
            d.level -= 1;
            d.restarts = saved;
        }
        d.run() catch {
            d.write_failed = true;
            return th.stackExhausted("デバッガの出力に失敗しました");
        };
        return Value.unwind;
    }

    fn run(d: *DebugLoop) Io.Writer.Error!void {
        const th = d.session.th;
        try d.stdout.flush();
        if (th.compiler_source) |src|
            try d.stderr.print("{s}:{d}:{d}: ", .{ src.path, src.loc.line, src.loc.col });
        try th.writeError(d.stderr);
        try d.stderr.writeByte('\n');
        try th.writeRestarts(d.stderr);
        try th.writeBacktrace(d.stderr);
        try d.stderr.flush();
        // clearError はトップレベル専用。外側の cleanup や脱出先は残す。
        th.fault = .none;
        th.err = .{};
        th.backtrace_len = 0;
        th.backtrace_depth = 0;
        const result = try inputLoop(d);
        if (result == .eof) {
            _ = th.call(th.rt.findSymbol(th.rt.cl, "ABORT").?.symbol, &.{});
        } else if (result == .failed) {
            _ = th.stackExhausted("デバッガの入力を読めません");
        }
    }

    const Step = struct {
        reader: *reader.Reader(vb.ValueBuilder),
        form: reader.Error!?Value = null,

        fn read(context: *anyopaque, th: *Thread) Value {
            const step: *Step = @ptrCast(@alignCast(context));
            step.form = step.reader.read();
            const maybe = step.form catch |err| {
                if (err == error.LispError) return Value.unwind;
                if (err == error.ReaderError) {
                    const diag = step.reader.diagnostic;
                    if (th.compiler_source) |src| src.loc = diag.loc;
                    step.form = error.LispError;
                    const input = th.rt.symbolPtr(th.rt.syms.@"*standard-input*").value;
                    return th.signal(.reader_error, diag.message, input, Value.unbound);
                }
                th.mv_count = 0;
                return Value.nil;
            };
            const form = maybe orelse {
                th.mv_count = 0;
                return Value.nil;
            };
            if (th.compiler_source) |src| src.loc = step.reader.start_loc orelse src.loc;
            th.mv_count = 2;
            th.mv[1] = th.rt.boolean(true);
            return form;
        }
    };

    fn evaluate(d: *DebugLoop, step: *Step) Value {
        const th = d.session.th;
        const previous = th.debugger;
        th.debugger = .{ .context = d, .frame_base = th.vm.fp + 1, .stop = stop, .reader = step, .read = Step.read };
        defer th.debugger = previous;
        return th.call(th.rt.findSymbol(th.rt.sys, "%REPL-EVAL").?.symbol, &.{ d.restarts, Value.fromFixnum(d.level) });
    }
};

/// テキストのフォームを順に読んで評価する。
/// repl が真なら、各フォームの値を印字し、エラーでも続ける。テキストの途中でフォームが終わっていなければ
/// incomplete を返し、consumed にそこまでのバイト数を書く。
fn evalText(
    s: *Session,
    gpa: std.mem.Allocator,
    text: []const u8,
    name: []const u8,
    interactive: bool,
    consumed: *usize,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) Io.Writer.Error!LoadResult {
    var src = reader.Source.init(text, 1);
    var b: vb.ValueBuilder = .{ .rt = s.rt, .th = s.th };
    var source: @import("../runtime/thread.zig").Thread.CompilerSource = .{ .path = name };
    defer source.deinit(s.th.rt.gpa);
    const previous_source = s.th.compiler_source;
    s.th.compiler_source = &source;
    defer s.th.compiler_source = previous_source;
    b.source = &source;
    var r = reader.Reader(vb.ValueBuilder).init(gpa, &src, &b, .{});
    defer r.deinit();
    var failed = false;
    while (true) {
        const start = src.pos;
        source.reset();
        const debug = if (interactive) s.debug else null;
        var step: DebugLoop.Step = .{ .reader = &r };
        var value: Value = Value.nil;
        if (debug) |d| {
            source.loc = src.loc();
            value = d.evaluate(&step);
            if (d.write_failed) return error.WriteFailed;
            if (value == Value.unwind and d.level != 0) return .unwind;
            // 読み取り中の abort はこの段で処理済み。残りの入力を破棄する。
            if (value != Value.unwind and step.form == error.LispError) break;
        } else step.form = r.read();
        const form = step.form catch |err| {
            s.th.finishExitIfPending();
            if (err == error.EndOfFile and interactive) {
                consumed.* = start;
                return .incomplete;
            }
            const d = r.diagnostic;
            try stdout.flush();
            if (err == error.StackExhausted) {
                _ = s.th.stackExhausted(d.message);
                if (s.debug != null and s.debug.?.level != 0) return .unwind;
            }
            if (err == error.LispError or err == error.StackExhausted) {
                // reader macro・#. の中のエラー：評価のエラーと同じに報告する
                try stderr.print("{s}:{d}:{d}: ", .{ name, d.loc.line, d.loc.col });
                try s.th.writeError(stderr);
                try stderr.writeByte('\n');
                try stderr.flush();
                s.th.clearError();
                consumed.* = text.len;
                return .failed;
            }
            const kind = switch (err) {
                error.EndOfFile => "END-OF-FILE",
                error.ReaderError => "READER-ERROR",
                error.OutOfMemory => "STORAGE-CONDITION",
                error.StackExhausted, error.LispError => unreachable,
            };
            try stderr.print("{s}:{d}:{d}: {s}: {s}\n", .{ name, d.loc.line, d.loc.col, kind, d.message });
            try stderr.flush();
            consumed.* = text.len;
            return .failed;
        } orelse if (value == Value.unwind) Value.nil else break;
        const loc = r.start_loc orelse src.loc();
        if (debug == null) {
            source.loc = loc;
            value = eval_mod.eval(s.th, form);
        }
        if (value == Value.unwind and s.script and @import("../primitives/streams.zig").isQuietScriptExit(s.th)) {
            // 標準入力の終わり・書けない標準出力：表示せずに正常に終える（SBCL 2.6.7 の --script と同じ）
            s.th.clearError();
            consumed.* = text.len;
            return .ok;
        }
        if (value == Value.unwind) {
            s.th.finishExitIfPending();
            try stdout.flush();
            try stderr.print("{s}:{d}:{d}: ", .{ name, loc.line, loc.col });
            try s.th.writeError(stderr);
            try stderr.writeByte('\n');
            try s.th.writeRestarts(stderr);
            try s.th.writeBacktrace(stderr);
            try stderr.flush();
            s.th.clearError();
            if (!interactive) {
                consumed.* = text.len;
                return .failed;
            }
            failed = true;
            if (src.pos == start) break;
            continue;
        }
        if (interactive and debug == null) {
            const count = s.th.mv_count;
            // 値は今の印字の変数に従って印字する（*print-base* など。Phase 24）
            for (0..count) |i| {
                if (!streams.printTo(s.th, stdout, if (i == 0) value else s.th.mv[i], true)) {
                    s.th.finishExitIfPending();
                    try stdout.flush();
                    try stderr.print("{s}:{d}:{d}: ", .{ name, loc.line, loc.col });
                    try s.th.writeError(stderr);
                    try stderr.writeByte('\n');
                    try stderr.flush();
                    s.th.clearError();
                    failed = true;
                    break;
                }
                try stdout.writeByte('\n');
            }
        }
    }
    consumed.* = text.len;
    return if (failed) .failed else .ok;
}

fn readFile(gpa: std.mem.Allocator, io: Io, path: []const u8, stderr: *Io.Writer) Io.Writer.Error!?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024 * 1024)) catch |err| {
        try stderr.print("zilisp: {s} を読めません: {t}\n", .{ path, err });
        return null;
    };
}

/// FILE のフォームを順に評価する
pub fn runScript(gpa: std.mem.Allocator, io: Io, options: Options, path: []const u8, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!Result {
    const text = (try readFile(gpa, io, path, stderr)) orelse return .failed;
    defer gpa.free(text);
    var s = Session.create(gpa, io, options, stdout) catch {
        try stderr.writeAll("zilisp: メモリが足りません\n");
        return .failed;
    };
    defer s.destroy(stderr);
    s.script = true;
    var consumed: usize = 0;
    if (try evalText(&s, gpa, text, path, false, &consumed, stdout, stderr) != .ok) return .failed;
    s.th.finishNormalExit();
    return .ok;
}

/// TEXT のフォームを順に評価する
pub fn runEval(gpa: std.mem.Allocator, io: Io, options: Options, text: []const u8, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!Result {
    var s = Session.create(gpa, io, options, stdout) catch {
        try stderr.writeAll("zilisp: メモリが足りません\n");
        return .failed;
    };
    defer s.destroy(stderr);
    var consumed: usize = 0;
    if (try evalText(&s, gpa, text, "--eval", false, &consumed, stdout, stderr) != .ok) return .failed;
    s.th.finishNormalExit();
    return .ok;
}

pub const prompt = "* ";

/// REPL。in から1行ずつ読み、フォームが揃うたびに評価して値を印字する。入力が終われば終わる。
/// 評価のエラーは報告して続ける（終了コードには影響しない。SBCL の REPL と同じ）。
/// フォームの途中で入力が終わった場合・入力を読めない場合・メモリが足りない場合は failed を返す
pub fn repl(s: *Session, gpa: std.mem.Allocator, in: *Io.Reader, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!Result {
    return runInput(s, gpa, in, stdout, stderr, true);
}

fn runInput(s: *Session, gpa: std.mem.Allocator, in: *Io.Reader, stdout: *Io.Writer, stderr: *Io.Writer, debug: bool) Io.Writer.Error!Result {
    // Lisp の READ と REPL は先読み分を含め同じ入力を使う。
    streams.shareStdinReader(s.th, in);
    defer streams.shareStdinReader(s.th, null);
    var d: DebugLoop = .{ .session = s, .gpa = gpa, .stdout = stdout, .stderr = stderr };
    if (debug) s.debug = &d;
    defer s.debug = null;
    return if (try inputLoop(&d) == .eof) .ok else .failed;
}

const LoopResult = enum { eof, failed, unwind };

fn inputLoop(d: *DebugLoop) Io.Writer.Error!LoopResult {
    const s = d.session;
    const gpa = d.gpa;
    const stdout = d.stdout;
    const stderr = d.stderr;
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    while (true) {
        if (pending.items.len == 0) switch (d.level) {
            0 => try stdout.writeAll(prompt),
            1 => try stdout.writeAll("0] "),
            else => try stdout.print("0[{d}] ", .{d.level}),
        };
        try stdout.flush();
        const line = streams.takeStdinLine(s.th) orelse {
            try stdout.writeByte('\n');
            if (d.level != 0) return .eof;
            if (std.mem.trim(u8, pending.items, " \t\r\n").len != 0) {
                // フォームの途中で入力が終わった：END-OF-FILE として報告する
                var consumed: usize = 0;
                _ = try evalText(s, gpa, pending.items, "<repl>", false, &consumed, stdout, stderr);
                return .failed;
            }
            return .eof;
        };
        pending.appendSlice(gpa, line) catch return outOfMemory(stderr);
        pending.append(gpa, '\n') catch return outOfMemory(stderr);
        var consumed: usize = 0;
        const result = try evalText(s, gpa, pending.items, "<repl>", true, &consumed, stdout, stderr);
        if (result == .unwind) return .unwind;
        if (result == .incomplete) {
            // 読み終わったフォームを除き、途中のフォームの続きを待つ
            const rest = pending.items.len - consumed;
            std.mem.copyForwards(u8, pending.items[0..rest], pending.items[consumed..]);
            pending.shrinkRetainingCapacity(rest);
        } else {
            pending.clearRetainingCapacity();
        }
    }
}

/// --load FILE の後、または引数なしで REPL を始める
pub fn runRepl(gpa: std.mem.Allocator, io: Io, options: Options, load: ?[]const u8, stdout: *Io.Writer, stderr: *Io.Writer) Io.Writer.Error!Result {
    var s = Session.create(gpa, io, options, stdout) catch {
        try stderr.writeAll("zilisp: メモリが足りません\n");
        return .failed;
    };
    defer s.destroy(stderr);
    if (load) |path| {
        const text = (try readFile(gpa, io, path, stderr)) orelse return .failed;
        defer gpa.free(text);
        var consumed: usize = 0;
        if (try evalText(&s, gpa, text, path, false, &consumed, stdout, stderr) != .ok) return .failed;
    }
    var buf: [64 * 1024]u8 = undefined;
    var fr: Io.File.Reader = .init(std_handles.stdin(), io, &buf);
    // --load の後のループは従来の非停止の動作を保つ。
    const result = try runInput(&s, gpa, &fr.interface, stdout, stderr, load == null);
    if (result == .ok) s.th.finishNormalExit();
    return result;
}

fn outOfMemory(stderr: *Io.Writer) Io.Writer.Error!LoopResult {
    try stderr.writeAll("zilisp: メモリが足りません\n");
    try stderr.flush();
    return .failed;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const Transcript = struct { text: []u8, result: Result };

fn replTranscript(input: []const u8) !Transcript {
    return replTranscriptOptions(input, .{});
}

fn replTranscriptOptions(input: []const u8, options: Options) !Transcript {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var s = try Session.create(testing.allocator, null, options, &out.writer);
    defer s.destroy(&err.writer);
    var in: Io.Reader = .fixed(input);
    const result = try repl(&s, testing.allocator, &in, &out.writer, &err.writer);
    try out.writer.writeAll("--\n");
    try out.writer.writeAll(err.written());
    return .{ .text = try out.toOwnedSlice(), .result = result };
}

test "repl reports END-OF-FILE when input ends inside a form" {
    for ([_][]const u8{ "(+ 1\n", "(+ 1 2) (list\n", "\"abc\n", "#| comment\n", "'\n" }) |input| {
        const t = try replTranscript(input);
        defer testing.allocator.free(t.text);
        testing.expectEqual(Result.failed, t.result) catch |e| {
            std.debug.print("input: {s}\n", .{input});
            return e;
        };
        try testing.expect(std.mem.indexOf(u8, t.text, "END-OF-FILE") != null);
    }
    // 空白とコメントだけで終わるのは正常
    const t = try replTranscript("(+ 1 2)\n  ; comment\n");
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
}

test "repl evaluates forms, waits for unfinished forms, and keeps going after errors" {
    const t = try replTranscript("(+ 1 2)\n(list 1\n 2 3) 'a\nundefined-var\n3\n(car 1)\nabort\n(setq x 5)\nx\n");
    defer testing.allocator.free(t.text);
    // 評価のエラーは終了コードに影響しない
    try testing.expectEqual(Result.ok, t.result);
    const got = t.text;
    try testing.expectEqualStrings(
        "* 3\n* (1 2 3)\nA\n* 0] * 0] * 5\n* 5\n* \n--\n" ++
            "<repl>:1:1: UNBOUND-VARIABLE: 変数 UNDEFINED-VAR に値がありません\n" ++
            "  使える restart:\n    0: [CONTINUE] Retry reading the variable.\n" ++
            "    1: [USE-VALUE] Use specified value.\n    2: [STORE-VALUE] Set specified value and use it.\n" ++
            "    3: [ABORT] トップレベルに戻る\n" ++
            "<repl>:1:1: TYPE-ERROR: 値 1 は型 LIST ではありません\n" ++
            "  使える restart:\n    0: [ABORT] トップレベルに戻る\n",
        got,
    );
}

test "repl prints all values (SBCL 2.6.7 style)" {
    const t = try replTranscript("(values 1 2)\n(values)\n(floor-dummy-not-called)\n");
    defer testing.allocator.free(t.text);
    try testing.expect(std.mem.startsWith(u8, t.text, "* 1\n2\n* * "));
}

test "errors inside functions report the call history" {
    const t = try replTranscript("(defun bt-f (x) (car x))\n(defun bt-g (y) (bt-f y))\n(bt-g 5)\n");
    defer testing.allocator.free(t.text);
    const want =
        \\<repl>:1:1: TYPE-ERROR: 値 5 は型 LIST ではありません
        \\  使える restart:
        \\    0: [ABORT] トップレベルに戻る
        \\  呼び出しの履歴（新しい順）:
        \\    0: BT-F
        \\    1: BT-G
        \\    2: （トップレベル）
        \\
    ;
    testing.expect(std.mem.indexOf(u8, t.text, want) != null) catch |e| {
        std.debug.print("{s}\n", .{t.text});
        return e;
    };
}

test "P30 REPL restart selection, dynamic environment and cleanup" {
    const t = try replTranscript(
        \\(defvar *dyn* 2)
        \\(defvar *clean* 0)
        \\(let ((*dyn* 77)) (restart-case (unwind-protect (error "bad") (incf *clean*)) (fix () (values 42 43))))
        \\99
        \\(list *dyn* *clean*)
        \\0
        \\(list *dyn* *clean*)
        \\(restart-case (car 1) (recover () :ok))
        \\recover
        \\(cerror "go" "oops")
        \\continue
        \\(restart-bind ((stay (lambda () (princ :here) 9))) (error "stop"))
        \\stay
        \\abort
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    try testing.expect(std.mem.startsWith(u8, t.text, "* *DYN*\n* *CLEAN*\n* 0] 99\n0] (77 0)\n0] 42\n43\n* (2 1)\n* 0] :OK\n* 0] NIL\n* 0] HERE0] * \n"));
}

test "P30 REPL interactive restart arguments and retry under GC stress" {
    const t = try replTranscriptOptions(
        \\(+ 4 nowhere)
        \\1
        \\(+ 1 2)
        \\(symbol-value 'unknown)
        \\store-value
        \\15
        \\unknown
        \\missing
        \\(setq missing 31)
        \\continue
        \\(let ((a 'hi)) (check-type a number) a)
        \\0
        \\(* 3 7)
        \\
    , .{ .gc_stress = true });
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    for ([_][]const u8{ "evaluated: 7\n", "evaluated: 15\n* 15\n", "0] 31\n0] 31\n", "evaluated: 21\n" }) |want|
        try testing.expect(std.mem.indexOf(u8, t.text, want) != null);
}

test "P30 REPL EOF while reading a restart argument" {
    const t = try replTranscript("missing\n1\n");
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    try testing.expect(std.mem.indexOf(u8, t.text, "0[2] \n0] \n* \n") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, t.text, "[USE-VALUE]"));
    try testing.expect(std.mem.indexOf(u8, t.text, "END-OF-FILE") != null);
}

test "P30 REPL reader evaluation, custom interactive function and result printing" {
    const t = try replTranscript(
        \\)
        \\0
        \\#.(error "read")
        \\abort
        \\#.(restart-case (error "bad") (fix (v) :interactive (lambda () (list (read))) (* v 3)))
        \\0
        \\14
        \\(setq *print-readably* t)
        \\#'car
        \\abort
        \\42
        \\
    );
    defer testing.allocator.free(t.text);
    testing.expect(std.mem.startsWith(u8, t.text, "* 0] * 0] * 0] 42\n* T\n* 0] * 42\n")) catch |err| {
        std.debug.print("{s}", .{t.text});
        return err;
    };
}

test "P30 REPL nested abort, direct top level and EOF" {
    const t = try replTranscript(
        \\(error "outer")
        \\(error "middle")
        \\(error "inner")
        \\0
        \\abort
        \\0
        \\(error "outer")
        \\(error "inner")
        \\1
        \\(error "eof")
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    try testing.expect(std.mem.startsWith(u8, t.text, "* 0] 0[2] 0[3] 0[2] 0] * 0] 0[2] * 0] \n* \n"));
    try testing.expect(std.mem.indexOf(u8, t.text, "0: [ABORT] デバッガの第2段に戻る\n    1: [ABORT] デバッガの第1段に戻る\n    2: [ABORT] トップレベルに戻る") != null);
}

test "P30 REPL debugger hook, invoke-debugger and handled errors" {
    const t = try replTranscript(
        \\(handler-case (car 1) (type-error () :handled))
        \\(let ((*debugger-hook* (lambda (c h) (princ (list (type-of c) (functionp h) *debugger-hook*))))) (invoke-debugger (make-condition 'simple-error :format-control "stop")))
        \\abort
        \\(catch 'ok (let ((*debugger-hook* (lambda (c h) (declare (ignore c h)) (throw 'ok :caught)))) (car 1)))
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expect(std.mem.startsWith(u8, t.text, "* :HANDLED\n* (SIMPLE-ERROR T NIL)0] * :CAUGHT\n"));
}

test "P30 REPL history shifts forms on abort and results on success" {
    const t = try replTranscript("*\n10\n(values 11 12)\n(values)\n(list * ** *** + ++ +++ / // /// -)\n(error \"oops\")\nabort\n+\n");
    defer testing.allocator.free(t.text);
    try testing.expect(std.mem.startsWith(u8, t.text, "* NIL\n* 10\n* 11\n12\n* * (NIL 11 10 (VALUES) (VALUES 11 12) 10 NIL (11 12) (10) (LIST * ** *** + ++ +++ / // /// -))\n* 0] * (ERROR \"oops\")\n"));
}

test "P30 REPL exit propagates through the debugger and runs cleanup" {
    // テストプロセスは終了させず、トップレベルで finishExitIfPending を呼ぶ直前まで調べる。
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var s = try Session.create(testing.allocator, null, .{}, &out.writer);
    defer s.destroy(&out.writer);
    var in: Io.Reader = .fixed("(unwind-protect (exit :code 7) (princ :done))\n");
    streams.shareStdinReader(s.th, &in);
    defer streams.shareStdinReader(s.th, null);
    var d: DebugLoop = .{ .session = &s, .gpa = testing.allocator, .stdout = &out.writer, .stderr = &out.writer };
    s.debug = &d;
    var src = reader.Source.init("(car 1)", 1);
    var builder: vb.ValueBuilder = .{ .rt = s.rt, .th = s.th };
    var r = reader.Reader(vb.ValueBuilder).init(testing.allocator, &src, &builder, .{});
    defer r.deinit();
    var step: DebugLoop.Step = .{ .reader = &r };
    try testing.expectEqual(Value.unwind, d.evaluate(&step));
    try testing.expectEqual(@as(?i32, 7), s.th.exit_code);
    try testing.expect(std.mem.endsWith(u8, out.written(), "0] DONE"));
}

test "P30 REPL recovers from exhausted VM stack and heap" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var s = try Session.create(testing.allocator, null, .{}, &out.writer);
    defer s.destroy(&out.writer);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const original = s.rt.heap.gpa;
    s.rt.heap.gpa = failing.allocator();
    defer s.rt.heap.gpa = original;
    // 最初のフォームだけ確保を失敗させる。同じスレッドで次の入力を処理できることを確かめる。
    var d: DebugLoop = .{ .session = &s, .gpa = testing.allocator, .stdout = &out.writer, .stderr = &out.writer };
    s.debug = &d;
    var consumed: usize = 0;
    try testing.expectEqual(LoadResult.failed, try evalText(&s, testing.allocator, "(make-array 1000000)", "<repl>", true, &consumed, &out.writer, &out.writer));
    s.debug = null;
    s.rt.heap.gpa = original;
    var in: Io.Reader = .fixed("(+ 2 3)\n(defun rec () (rec))\n(rec)\n(+ 4 5)\n");
    try testing.expectEqual(Result.ok, try repl(&s, testing.allocator, &in, &out.writer, &out.writer));
    try testing.expect(failing.has_induced_failure);
    testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "STORAGE-CONDITION")) catch |err| {
        std.debug.print("{s}", .{out.written()});
        return err;
    };
    try testing.expect(std.mem.indexOf(u8, out.written(), "* 5\n") != null);
    try testing.expect(std.mem.endsWith(u8, out.written(), "* 9\n* \n"));
}

test "P30 REPL debugger IO syntax and decimal restart index" {
    const t = try replTranscript(
        \\(let ((*print-base* 2)) (error "two"))
        \\(list 5 *print-base*)
        \\abort
        \\(let ((*read-base* 2) (*print-base* 2) (*print-length* 1) (*print-level* 1) (*print-readably* t)) (list (restart-case (error "five ~S" 5) (a () 0) (b () 1) (c () :wrong) (d () 3) (e () 4) (f () 5) (g () 6) (h () 7) (i () 8) (j () 9) (k () :report (lambda (s) (format s "pick ~S" 10)) :right)) *read-base* *print-base* *print-length* *print-level* *print-readably*))
        \\(list 5 *read-base* *print-base* *print-length* *print-level* *print-readably*)
        \\10
        \\(list 5 *read-base* *print-base* *print-length* *print-level* *print-readably*)
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    for ([_][]const u8{ "0] (5 10)\n", "five 5", "[K] pick 10", "0] (5 10 10 12 6 NIL)\n0] (:RIGHT 2 2 1 1 T)\n* (5 10 10 NIL NIL NIL)" }) |want| {
        testing.expect(std.mem.indexOf(u8, t.text, want) != null) catch |err| {
            std.debug.print("missing {s} in {s}", .{ want, t.text });
            return err;
        };
    }
}

test "P30 REPL debugger IO redirected standard streams" {
    const t = try replTranscript(
        \\(with-output-to-string (s) (let ((*standard-output* s) (*standard-input* (make-string-input-stream "88"))) (cerror "go" "bad") (write 3)))
        \\(progn (princ "hidden") (read))
        \\continue
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    try testing.expect(std.mem.startsWith(u8, t.text, "* 0] 88\n0] \"hidden3\"\n"));
}

test "P30 REPL debugger IO Zig condition and dynamic bindings" {
    const t = try replTranscript(
        \\(defvar *rt* (copy-readtable))
        \\(defvar *dyn* 42)
        \\(let ((*package* (find-package "CL")) (*dyn* 55) (*readtable* *rt*) (*print-pretty* nil) (*print-base* 2) (*read-suppress* t)) (restart-case (car 5) (fix () :report (lambda (s) (format s "fix ~S" 5)) (list *print-base* *read-suppress* (eq cl-user::*rt* *readtable*)))))
        \\(list 5 *print-base* *print-pretty* (eq cl-user::*rt* *readtable*) (package-name *package*) cl-user::*dyn*)
        \\0
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    for ([_][]const u8{ "fix 5", "0] (5 10 NIL NIL \"COMMON-LISP\" 55)\n0] (2 T T)" }) |want| {
        testing.expect(std.mem.indexOf(u8, t.text, want) != null) catch |err| {
            std.debug.print("missing {s} in {s}", .{ want, t.text });
            return err;
        };
    }
}

test "P30 REPL debugger IO nested settings" {
    const t = try replTranscript(
        \\(defvar *pp* (copy-pprint-dispatch))
        \\(let ((*print-pprint-dispatch* *pp*) (*print-base* 2)) (cerror "more" "x") (list *print-base* (eq *print-pprint-dispatch* *pp*)))
        \\(list (eq *print-pprint-dispatch* *pp*) *print-base*)
        \\(setq *print-base* 8)
        \\(error "nested")
        \\(list 9 *print-base*)
        \\abort
        \\(list 9 *print-base*)
        \\continue
        \\
    );
    defer testing.allocator.free(t.text);
    try testing.expectEqual(Result.ok, t.result);
    try testing.expect(std.mem.startsWith(u8, t.text, "* *PP*\n* 0] (NIL 10)\n0] 10\n0] 0[2] (9 10)\n0[2] 0] (11 10)\n0] (2 T)\n"));
}

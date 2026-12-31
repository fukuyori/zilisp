//! load（Phase 22。CLHS load）：ファイルのフォームを順に読んで評価する。
//!
//! - パス名指定子は *default-pathname-defaults* と併合する。入力ストリームは現在位置から読む。
//! - 読み込みの間、*package*・*readtable*・*load-pathname*・*load-truename* を束縛する。
//! - フォームは1つ読むごとに評価する（後のフォームの読み方を、in-package などが変えるため）。
//! - :if-does-not-exist が NIL なら、ファイルがなければ NIL を返す。

const std = @import("std");
const Io = std.Io;
const Value = @import("../values/value.zig").Value;
const Thread = @import("../runtime/thread.zig").Thread;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const reader = @import("../reader/reader.zig");
const vb = @import("../reader/value_builder.zig");
const eval_mod = @import("../compiler/eval.zig");
const pathnames = @import("pathnames.zig");
const streams = @import("streams.zig");
const keyargs = @import("keyargs.zig");

/// ASDF を使わない場合は、本体の文字列もフォームも作らない。
pub fn asdfSource(th: *Thread, _: []const Value) Value {
    return th.rt.makeString(@embedFile("../lisp/asdf.lisp")) catch th.outOfMemory();
}

fn cl(th: *Thread, name: []const u8) Value {
    return (th.rt.findSymbol(th.rt.cl, name) orelse unreachable).symbol;
}

/// (eval フォーム)：空の字句環境で評価する（CLHS eval。コンパイルしてから VM で実行する。Phase 25）
pub fn evalFn(th: *Thread, args: []const Value) Value {
    return eval_mod.eval(th, args[0]);
}

/// (load ファイル &key verbose print if-does-not-exist external-format)：読み込めば T
pub fn load(th: *Thread, args: []const Value) Value {
    const rt = th.rt;
    var kv: [4]?Value = undefined;
    if (!keyargs.parse(th, args[1..], &.{ "VERBOSE", "PRINT", "IF-DOES-NOT-EXIST", "EXTERNAL-FORMAT" }, &kv)) return Value.unwind;
    const verbose = (kv[0] orelse rt.symbolPtr(cl(th, "*LOAD-VERBOSE*")).value) != Value.nil;
    const print = (kv[1] orelse rt.symbolPtr(cl(th, "*LOAD-PRINT*")).value) != Value.nil;
    if (kv[3]) |ef| if (ef != (rt.internKeyword("DEFAULT") catch return th.outOfMemory()) and ef != (rt.internKeyword("UTF-8") catch return th.outOfMemory()))
        return th.signal(.unimplemented, "LOAD の :external-format は :default か :utf-8 だけです", ef, Value.unbound);
    const spec = args[0];
    const depth = th.binding_depth;
    defer th.unbindTo(depth);
    if (streams.isStream(spec)) {
        const input = streams.inputDesignator(th, spec) orelse return Value.unwind;
        if (!bindLoad(th, streams.inputPath(input), verbose)) return Value.unwind;
        while (true) {
            const form = streams.read(th, &.{ input, Value.nil, Value.unbound });
            if (form == Value.unbound) break;
            if (form == Value.unwind or !evaluate(th, form, print)) return Value.unwind;
        }
        th.mv_count = 1;
        return rt.t;
    }
    const path = pathnames.osName(th, spec) orelse return Value.unwind;
    defer rt.gpa.free(path);
    const io = rt.io orelse return th.signal(.unimplemented, "この環境では LOAD でファイルを読めません", spec, Value.unbound);
    const text = Io.Dir.cwd().readFileAlloc(io, path, rt.gpa, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            if (kv[2]) |ide| if (ide == Value.nil) return Value.nil;
            return th.signal(.file_error, "ファイルがありません", spec, Value.unbound);
        },
        error.OutOfMemory => return th.outOfMemory(),
        else => return th.signal(.file_error, "ファイルを読めません", spec, Value.unbound),
    };
    defer rt.gpa.free(text);

    if (!bindLoad(th, path, verbose)) return Value.unwind;

    var src = reader.Source.init(text, 0);
    var b: vb.ValueBuilder = .{ .rt = rt, .th = th };
    var source: @import("../runtime/thread.zig").Thread.CompilerSource = .{ .path = path };
    defer source.deinit(th.rt.gpa);
    const previous_source = th.compiler_source;
    th.compiler_source = &source;
    defer th.compiler_source = previous_source;
    b.source = &source;
    var r = reader.Reader(vb.ValueBuilder).init(rt.gpa, &src, &b, .{});
    defer r.deinit();
    while (true) {
        source.reset();
        const form = r.read() catch |err| switch (err) {
            error.OutOfMemory => return th.outOfMemory(),
            error.EndOfFile => return th.signal(.end_of_file, "ファイルの途中でフォームが終わっています", spec, Value.unbound),
            error.ReaderError => return th.signal(.reader_error, r.diagnostic.message, spec, Value.unbound),
            error.StackExhausted => return th.stackExhausted(r.diagnostic.message),
            error.LispError => return Value.unwind,
        } orelse break;
        source.loc = r.start_loc orelse src.loc();
        if (!evaluate(th, form, print)) return Value.unwind;
    }
    th.mv_count = 1;
    return rt.t;
}

/// ファイル名を持たない入力（標準入力・文字列など）では両方とも NIL。
fn bindLoad(th: *Thread, path: ?[]const u8, verbose: bool) bool {
    const rt = th.rt;
    const pathname = if (path) |name| pathnames.parse(rt, name) catch return failOom(th) else Value.nil;
    if (th.bind(rt.package_sym, rt.symbolPtr(rt.package_sym).value) == Value.unwind or
        th.bind(rt.syms.@"*readtable*", rt.symbolPtr(rt.syms.@"*readtable*").value) == Value.unwind or
        th.bind(cl(th, "*LOAD-PATHNAME*"), pathname) == Value.unwind) return false;
    const truename = if (path) |name| pathnames.probeName(th, name) else Value.nil;
    if (truename == Value.unwind or th.bind(cl(th, "*LOAD-TRUENAME*"), truename) == Value.unwind) return false;
    if (verbose) {
        const out = streams.outputDesignator(th, null) orelse return false;
        if (streams.freshLine(th, &.{out}) == Value.unwind or !streams.emit(th, out, "; loading ")) return false;
        if (pathname != Value.nil) {
            if (streams.prin1(th, &.{ pathname, out }) == Value.unwind) return false;
        } else if (!streams.emit(th, out, "stream")) return false;
        if (!streams.emit(th, out, "\n")) return false;
    }
    return true;
}

fn failOom(th: *Thread) bool {
    _ = th.outOfMemory();
    return false;
}

fn evaluate(th: *Thread, form: Value, print: bool) bool {
    const result = eval_mod.eval(th, form);
    if (result == Value.unwind) return false;
    if (!print) return true;
    // 印字中に Lisp の関数を呼んでも残りの多値が消えないようにする。
    var values = th.valuesToList(result) catch return failOom(th);
    const root = th.rt.roots.register(values) catch return failOom(th);
    defer _ = th.rt.roots.unregister(root);
    const out = streams.outputDesignator(th, null) orelse return false;
    if (streams.freshLine(th, &.{out}) == Value.unwind or !streams.emit(th, out, "; ")) return false;
    while (values.isCons()) {
        if (streams.prin1(th, &.{ Runtime.consPtr(values).car, out }) == Value.unwind) return false;
        values = Runtime.consPtr(values).cdr;
        if (values.isCons() and !streams.emit(th, out, ", ")) return false;
    }
    return streams.emit(th, out, "\n");
}

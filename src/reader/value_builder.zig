//! Reader が読んだものから Lisp の値（Value）を作る Builder（詳細設計 §5、§8）。
//!
//! 整数は fixnum の範囲を超えれば bignum に、比は約分して ratio（分母が 1 なら整数）にする（Phase 20）。

const std = @import("std");
const reader = @import("reader.zig");
const rt_mod = @import("../runtime/runtime.zig");
const Runtime = rt_mod.Runtime;
const Value = rt_mod.Value;
const Diagnostic = reader.Diagnostic;
const SourceLoc = reader.SourceLoc;
const Error = reader.Error;
const Thread = @import("../runtime/thread.zig").Thread;
const readtable = @import("readtable.zig");
const arrays = @import("../primitives/arrays.zig");

pub const ValueBuilder = struct {
    rt: *Runtime,
    /// 真なら、パッケージ修飾のパッケージがなければ空のパッケージを作る（ネイティブの定数を起動時に読むとき。Phase 22）。
    /// このときは、印字の変数・*readtable* によらず標準の構文で読む（定数は標準の構文で書いてある）
    create_packages: bool = false,
    /// reader macro・#. を呼ぶスレッド（なければ使えない。Phase 24）
    th: ?*Thread = null,
    source: ?*Thread.CompilerSource = null,
    /// ユーザーの reader macro を呼んでいる間の、外側の Reader の backquote の深さ（recursive な read が引き継ぐ）
    bq_depth: usize = 0,
    /// 今の *readtable*（標準の構文なら NIL：Reader は標準の表で読む）
    readtable: Value = Value.nil,
    /// Source が読んでいるストリーム（reader macro に渡す）と、Source の先頭のストリームの中の位置
    stream: Value = Value.nil,
    stream_base: usize = 0,
    /// ストリームが Latin-1（Source は UTF-8 にした写し）
    latin1: bool = false,
    /// #n= のラベル（((n . オブジェクト) …)。recursive の read は外側の表を使う）
    labels: Value = Value.nil,
    labels_ptr: ?*Value = null,
    /// ストリームの位置を、Reader が読んだところまで進める関数（ストリームから読むとき。readOp が設定する）。
    /// Builder の中からエラーを通知する前に呼ぶ（handler がその場でストリームを読むため。Codex のレビュー P25 2回目 #1）
    sync_position: ?SyncPosition = null,

    pub const SyncPosition = struct {
        ctx: *anyopaque,
        f: *const fn (*anyopaque) void,
    };

    pub inline fn stackOk(b: *const ValueBuilder) bool {
        return if (b.th) |th| th.stackOk() else @import("../runtime/stack.zig").stackOk();
    }

    fn syncPosition(b: *ValueBuilder) void {
        if (b.sync_position) |s| s.f(s.ctx);
    }

    pub const Datum = Value;
    /// 組み立て中のリスト（先頭と最後の cons）
    pub const List = struct { start: SourceLoc, head: Value = Value.nil, last: Value = Value.nil, count: usize = 0 };

    fn fail(diag: *Diagnostic, loc: SourceLoc, message: []const u8) Error {
        diag.* = .{ .loc = loc, .message = message };
        return error.ReaderError;
    }

    /// read のたびに、Options を今の値にする（*read-base*・*read-default-float-format*・*read-suppress*・*readtable*。Phase 24）
    pub fn beginRead(b: *ValueBuilder, opts: *reader.Options) void {
        if (b.labels_ptr == null) b.labels = Value.nil;
        if (b.create_packages) {
            b.readtable = Value.nil;
            return;
        }
        const rt = b.rt;
        const tv = readtable.current(rt);
        opts.case = readtable.caseOf(tv);
        b.readtable = if (readtable.ptr(tv).header.flags & readtable.Table.standard_flag != 0) Value.nil else tv;
        const base = rt.symbolPtr(rt.syms.@"*read-base*").value;
        if (base.isFixnum() and base.asFixnum() >= 2 and base.asFixnum() <= 36) opts.read_base = @intCast(base.asFixnum());
        const ff = rt.symbolPtr(rt.syms.@"*read-default-float-format*").value;
        opts.default_float = if (ff == rt.syms.@"double-float" or ff == rt.syms.@"long-float") .double else .single;
        const sup = rt.symbolPtr(rt.syms.@"*read-suppress*").value;
        opts.suppress = sup != Value.nil and sup != Value.unbound;
    }

    const FeatureBindings = union(enum) { depth: usize, package: Value };

    /// 機能式の間だけ KEYWORD で読む。読み飛ばしの中でも機能式自体は読み飛ばさない。
    pub fn beginFeature(b: *ValueBuilder) Error!FeatureBindings {
        const rt = b.rt;
        if (b.th) |th| {
            const depth = th.binding_depth;
            errdefer th.unbindTo(depth);
            if (th.bind(rt.package_sym, rt.keyword.obj) == Value.unwind or
                th.bind(rt.syms.@"*read-suppress*", Value.nil) == Value.unwind) return error.LispError;
            return .{ .depth = depth };
        }
        const pkg = rt.symbolPtr(rt.package_sym);
        const saved = pkg.value;
        pkg.value = rt.keyword.obj;
        return .{ .package = saved };
    }

    pub fn endFeature(b: *ValueBuilder, saved: FeatureBindings) void {
        switch (saved) {
            .depth => |depth| b.th.?.unbindTo(depth),
            .package => |pkg| b.rt.symbolPtr(b.rt.package_sym).value = pkg,
        }
    }

    /// ドット対や循環のあるリストを退け、機能式や *features* の走査が止まるようにする。
    fn properList(list: Value) bool {
        var slow = list;
        var fast = list;
        while (fast.isCons()) {
            fast = Runtime.consPtr(fast).cdr;
            if (!fast.isCons()) break;
            fast = Runtime.consPtr(fast).cdr;
            slow = Runtime.consPtr(slow).cdr;
            if (slow == fast) return false;
        }
        return fast == Value.nil;
    }

    pub fn evalFeature(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, expr: Value) Error!bool {
        // 同じ read の途中で reader macro が *features* を書き換えることもある。
        const list = b.rt.symbolPtr(b.rt.syms.@"*features*").value;
        if (!properList(list)) return b.typeFail(diag, loc, list, "LIST");
        return b.featureTest(diag, loc, expr, list);
    }

    fn featureTest(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, expr: Value, list: Value) Error!bool {
        if (!b.stackOk()) return diag.stackExhausted(loc);
        if (Runtime.isSymbol(expr)) {
            var x = list;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
                if (Runtime.consPtr(x).car == expr) return true;
            }
            return false;
        }
        if (!expr.isCons() or !properList(expr)) return fail(diag, loc, "機能式にはシンボルかリストが必要です");
        const op = Runtime.consPtr(expr).car;
        var args = Runtime.consPtr(expr).cdr;
        // 修飾のない演算子はキーワード。SBCL と同じく、明示した CL:AND なども認める。
        const rt = b.rt;
        if (op == try rt.internKeyword("NOT") or op == rt.syms.not) {
            if (!args.isCons() or Runtime.consPtr(args).cdr != Value.nil)
                return fail(diag, loc, "NOT の機能式には要素を1つだけ書きます");
            return !try b.featureTest(diag, loc, Runtime.consPtr(args).car, list);
        }
        const all = op == try rt.internKeyword("AND") or op == rt.cl.external.get("AND");
        if (!all and op != try rt.internKeyword("OR") and op != rt.cl.external.get("OR"))
            return fail(diag, loc, "機能式の演算子は AND・OR・NOT です");
        while (args.isCons()) : (args = Runtime.consPtr(args).cdr) {
            const v = try b.featureTest(diag, loc, Runtime.consPtr(args).car, list);
            if (v != all) return v;
        }
        return all;
    }

    /// 標準でない readtable で読むか（Reader が read の始めに聞く）
    pub fn customSyntax(b: *ValueBuilder) bool {
        return b.readtable != Value.nil;
    }

    pub fn charInfo(b: *ValueBuilder, cp: u21) ?reader.CharInfo {
        if (b.readtable == Value.nil) return null;
        return readtable.charInfo(b.rt, b.readtable, cp);
    }

    pub fn dispatchInfo(b: *ValueBuilder, disp: u21, sub: u21) ?reader.Macro {
        if (b.readtable == Value.nil) return null;
        return readtable.dispatchInfo(b.rt, b.readtable, disp, sub);
    }

    /// Source の位置 → ストリームの位置
    fn toStreamPos(b: *ValueBuilder, src: *reader.Source, pos: usize) usize {
        if (!b.latin1) return b.stream_base + pos;
        var n: usize = 0;
        for (src.text[0..pos]) |c| if (c & 0xC0 != 0x80) {
            n += 1;
        };
        return b.stream_base + n;
    }

    /// ストリームの位置 → Source の位置
    fn fromStreamPos(b: *ValueBuilder, src: *reader.Source, pos: usize) usize {
        const rel = pos -| b.stream_base;
        if (!b.latin1) return @min(rel, src.text.len);
        var chars: usize = 0;
        var i: usize = 0;
        while (i < src.text.len and chars < rel) : (i += 1) {
            if (src.text[i] & 0xC0 != 0x80) chars += 1;
        }
        while (i < src.text.len and src.text[i] & 0xC0 == 0x80) i += 1;
        return i;
    }

    /// ユーザー定義の reader macro を呼ぶ（Phase 24）。(関数 ストリーム 文字) か、dispatch なら (関数 ストリーム 文字 引数)。
    /// ストリームの位置を Source の位置に合わせてから呼び、呼んだ後の位置まで Source を進める。値がなければ null
    /// suppress（読み飛ばしの最中）なら、*read-suppress* を真に束縛して呼び（マクロの中の read も読み飛ばす）、値は NIL にする
    /// （SBCL と同じ。#+ で読み飛ばす中の #. を評価しない。Codex のレビュー 0.3 #1・#6）
    pub fn callMacro(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, src: *reader.Source, f_raw: u64, cp: u21, arg: ?usize, dispatch: bool, suppress: bool, bq_depth: usize) Error!?Value {
        const th = b.th orelse return fail(diag, loc, "ここではユーザー定義の reader macro を使えません");
        const streams = @import("../primitives/streams.zig");
        if (b.stream == Value.nil) {
            // テキストを読んでいる（load・read-from-string）：同じテキストの文字列の入力ストリームを作る
            b.stream = streams.makeStringInputBytes(th, src.text) orelse return error.LispError;
            b.stream_base = 0;
            b.latin1 = false;
        }
        const s = b.stream;
        streams.setReadPosition(s, b.toStreamPos(src, src.pos));
        var argv: [3]Value = .{ s, Value.fromChar(cp), if (arg) |n| Value.fromFixnum(@intCast(n)) else Value.nil };
        const saved = th.read_builder;
        th.read_builder = b;
        defer th.read_builder = saved;
        // マクロの中の recursive な read は、外側の backquote の深さで読む（Codex のレビュー 0.3 #4）
        const saved_bq = b.bq_depth;
        b.bq_depth = bq_depth;
        defer b.bq_depth = saved_bq;
        const depth = th.binding_depth;
        if (suppress and th.bind(b.rt.syms.@"*read-suppress*", b.rt.t) == Value.unwind) return error.LispError;
        th.mv_count = 1;
        const r = th.call(Value.fromRaw(f_raw), argv[0..if (dispatch) 3 else 2]);
        th.unbindTo(depth);
        if (r == Value.unwind) return error.LispError;
        const count = th.mv_count;
        // 標準入力は読み足すとバッファが動くので、Source のテキストを取り直す
        if (!b.latin1) if (streams.readBuffer(s)) |buf| {
            src.text = buf[@min(b.stream_base, buf.len)..];
        };
        src.seekTo(b.fromStreamPos(src, streams.readPosition(s)));
        if (count == 0) return null;
        if (suppress) return Value.nil;
        return r;
    }

    /// #.：*read-eval* が真ならフォームを評価する（偽なら reader-error。CLHS 2.4.8.6）
    /// ストリームから読んでいるなら、評価の前にストリームの位置を Source に合わせ、評価の後にバッファと位置を取り直す
    /// （評価の中の read-line などが標準入力を読み足すと、バッファが動く。Codex のレビュー 0.3 修正の修正の修正 #1）
    pub fn readEval(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, src: *reader.Source, form: Value) Error!Value {
        const rt = b.rt;
        if (rt.symbolPtr(rt.syms.@"*read-eval*").value == Value.nil) return fail(diag, loc, "*READ-EVAL* が偽なので #. は使えません");
        const th = b.th orelse return fail(diag, loc, "ここでは #. を使えません");
        const streams = @import("../primitives/streams.zig");
        const s = b.stream;
        if (s != Value.nil) streams.setReadPosition(s, b.toStreamPos(src, src.pos));
        const v = @import("../compiler/eval.zig").eval(th, form);
        if (s != Value.nil) {
            if (!b.latin1) if (streams.readBuffer(s)) |buf| {
                src.text = buf[@min(b.stream_base, buf.len)..];
            };
            src.seekTo(b.fromStreamPos(src, streams.readPosition(s)));
        }
        if (v == Value.unwind) return error.LispError;
        return v;
    }

    pub fn complex(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, form: Value) Error!Value {
        const th = b.th orelse b.rt.thread orelse return fail(diag, loc, "#C を読める実行環境がありません");
        var tail = form;
        var parts: [2]Value = undefined;
        for (&parts, 0..) |*v, i| {
            if (i == 1 and !tail.isList()) return b.typeFail(diag, loc, tail, "LIST");
            if (!tail.isCons()) return fail(diag, loc, "#C には実部と虚部の 2 個の実数が必要です");
            v.* = Runtime.consPtr(tail).car;
            if (@import("../primitives/numbers.zig").toNum(v.*) == null) return b.typeFail(diag, loc, v.*, "REAL");
            tail = Runtime.consPtr(tail).cdr;
        }
        if (!tail.isList()) return b.typeFail(diag, loc, tail, "LIST");
        if (tail != Value.nil) return fail(diag, loc, "#C には実部と虚部の 2 個の実数が必要です");
        const z = @import("../primitives/numbers.zig").complex(th, &parts);
        if (z == Value.unwind) return fail(diag, loc, "#C の数値が正しくありません");
        return z;
    }

    /// #S(名前 スロット 値 …)：構造体の標準の構築子（キーワードの引数のもの）を呼んで作る（CLHS 2.4.8.13。Phase 26）。
    /// 形の検査と構築子の呼び出しは Lisp の zl-sys::%read-structure（boot.lisp）。値が構造体でなく数なら誤りの種類
    pub fn structure(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, src: *reader.Source, form: Value, bq_depth: usize) Error!Value {
        const rt = b.rt;
        if (form.isCons() and Runtime.consPtr(form).car == rt.findSymbol(rt.cl, "RANDOM-STATE").?.symbol) {
            var tail = Runtime.consPtr(form).cdr;
            var words: [4]u64 = undefined;
            for (&words) |*word| {
                if (!tail.isCons()) return fail(diag, loc, "乱数状態の表現が正しくありません");
                const v = Runtime.consPtr(tail).car;
                if (v.isFixnum() and v.asFixnum() >= 0) {
                    word.* = @intCast(v.asFixnum());
                } else if (Runtime.kindOf(v) == .bignum) {
                    word.* = Runtime.bignumConst(v).toInt(u64) catch return fail(diag, loc, "乱数状態の表現が正しくありません");
                } else return fail(diag, loc, "乱数状態の表現が正しくありません");
                tail = Runtime.consPtr(tail).cdr;
            }
            if (tail != Value.nil or std.mem.allEqual(u64, &words, 0)) return fail(diag, loc, "乱数状態の表現が正しくありません");
            return rt.makeRandomState(words);
        }
        const th = b.th orelse return fail(diag, loc, "ここでは #S を使えません（構造体のリテラルは、実行時に読むときだけ使えます）");
        const f = if (rt.sys_read_structure == Value.nil) Value.nil else rt.symbolPtr(rt.sys_read_structure).function;
        if (!f.isFunctionPointer()) return fail(diag, loc, "ここでは #S を使えません");
        // 解決していない #n= のラベルがある間は、スロットの型を検査しない読み取り用の構築子で作る（zl-sys::%read-structure の
        // 2 つ目の引数）：スロットに #n# の仮の値が入りうる（#S の引数に書いてある場合も、initform の recursive な read が
        // 読む場合もある）。仮の値のままで検査すると、正しい値を拒み（型が構造体のとき）、誤った値を通す（型が list のとき。
        // 仮の値は cons）。できた構造体は、中に仮の値があれば検査待ちに置いて、すべて置き換わってから確かめ（labelFinish）、
        // なければその場で確かめる。検査を省略するのは、この構造体のスロットだけ（initform の中の別の構築子・setf は、
        // いつもどおり検査する。Codex のレビュー P26 1回目 #1・2回目 #1・3回目 #1・4回目・9回目 #1）
        const pending = b.hasPendingLabel();
        var argv: [2]Value = .{ form, rt.boolean(pending) };
        // #. と同じく、構築子を呼ぶ前にストリームの位置を Source に合わせ、戻った後にバッファと位置を取り直す：
        // 構築子のエラー（スロットの型・知らないキーワード）の後、同じストリームの続きを読める（Codex のレビュー P26
        // 6回目 #2）。initform が同じストリームを読んだら、その続きから読む（7回目 #1）
        const streams = @import("../primitives/streams.zig");
        const stream = b.stream;
        if (stream != Value.nil) streams.setReadPosition(stream, b.toStreamPos(src, src.pos)) else b.syncPosition();
        // 構築子を呼んでいる間、recursive な read（initform の (read s t nil t)）がこの読み取りのラベルの表を使えるように、
        // 今の builder を知らせる（reader macro を呼ぶときと同じ。Codex のレビュー P26 8回目 #1）
        // recursive な read は、外側の backquote の深さで読む（initform が `(#S(s) ,x) の ,x を読める。9回目 #2）
        const saved_builder = th.read_builder;
        th.read_builder = b;
        const saved_bq = b.bq_depth;
        b.bq_depth = bq_depth;
        th.mv_count = 1;
        var r = th.call(f, &argv);
        // 読み取り用の構築子で作った構造体は、中に仮の値がないと分かれば、その場で型を確かめる。あるか、大きくて
        // 調べきれなければ（4,096 個より多くのオブジェクト）、検査待ちに置く（labelFinish が、調べた結果を使い回しながら
        // 確かめる。#S のたびに大きな共有データをたどらない。その場合、型のエラーの通知はラベルの終わりまで遅れる）。
        // その場の検査も、構築子と同じ読み取りの環境（builder・backquote の深さ・ストリームの位置）で行う。ただし、
        // エラーの handler の中の recursive な read は、外側のラベルを参照できない（#. の中のエラーでも同じ。handler には
        // 読み取りの途中の状態を引き継がない：src/runtime/thread.zig の callSignalHook。Codex のレビュー P26 10回目 #3 は、
        // Phase 26 より前からの制限として別に扱う）
        var defer_check = false;
        if (r != Value.unwind and pending and r.isOther() and Runtime.kindOf(r) == .structure) {
            th.mv_count = 1;
            const has = containsPlaceholderLimited(rt, r, 4096) catch null;
            if (has != null and !has.?) {
                const cf = if (rt.sys_check_structure == Value.nil) Value.nil else rt.symbolPtr(rt.sys_check_structure).function;
                if (cf.isFunctionPointer()) {
                    var cargv: [1]Value = .{r};
                    if (th.call(cf, &cargv) == Value.unwind) r = Value.unwind;
                }
            } else defer_check = true;
        }
        b.bq_depth = saved_bq;
        th.read_builder = saved_builder;
        if (stream != Value.nil) {
            if (!b.latin1) if (streams.readBuffer(stream)) |buf| {
                src.text = buf[@min(b.stream_base, buf.len)..];
            };
            src.seekTo(b.fromStreamPos(src, streams.readPosition(stream)));
        }
        if (r == Value.unwind) return error.LispError;
        th.mv_count = 1;
        if (!r.isFixnum()) {
            if (defer_check) {
                // 後で確かめる構造体は、ラベルの表の (unbound . 構造体のリスト) の項目に足す（recursive の read も同じ表を
                // 使う。ラベルの番号の項目とは car で区別できる。項目は 1 つだけなので、#n# がラベルを探す時間は増えない）
                const d = b.deferredEntry() orelse blk: {
                    const e = try rt.cons(Value.unbound, Value.nil);
                    const cell = b.labelsCell();
                    cell.* = try rt.cons(e, cell.*);
                    break :blk e;
                };
                Runtime.consPtr(d).cdr = try rt.cons(r, Runtime.consPtr(d).cdr);
            }
            return r;
        }
        return fail(diag, loc, switch (r.asFixnum()) {
            1 => "#S の後には (構造体の名前 スロット 値 …) の形のリストが必要です",
            2 => "#S の構造体が定義されていません",
            3 => "#S の構造体には、標準の構築子（キーワードの引数の構築子）がありません",
            5 => "#S の構造体の構築子が、まだ定義されていません（構造体のリテラルは、定義を実行した後にだけ読めます）",
            else => "#S のスロットと値の並びが正しくありません",
        });
    }

    /// #nA と #A(次元 要素の型 . 中身)：配列を作る（SBCL 2.6.7 の sharp-A。Phase 24）。
    /// ネイティブの定数の読み込みはスレッドなしで読むので、make-array を呼ばずにここで作る。
    /// 中身の誤りは SBCL の make-array と同じ種類のエラー（スレッドがなければ reader-error）
    pub fn array(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, rank: ?usize, contents: Value) Error!Value {
        const gpa = b.rt.gpa;
        var dims: std.ArrayList(usize) = .empty;
        defer dims.deinit(gpa);
        if (rank) |r| {
            // 各軸の長さは、その軸の最初の要素の長さ（長さ 0 の軸より後ろの軸も 0。CLHS 2.4.8.12）
            var seq = contents;
            for (0..r) |axis| {
                const len = try b.readSeqLength(diag, loc, seq, true);
                try dims.append(gpa, len);
                if (axis + 1 != r and len != 0) seq = arrays.seqElt(seq, 0);
            }
            return b.makeReadArray(diag, loc, dims.items, contents, false);
        }
        // 次元の数がない #A は (次元 要素の型 . 中身) の形（SBCL が特殊化した配列を読み戻せる形で印字するときの形）
        if (!contents.isCons() or !Runtime.consPtr(contents).cdr.isCons())
            return fail(diag, loc, "#A の後には、#nA(中身) か (次元 要素の型 . 中身) が必要です");
        const dspec = Runtime.consPtr(contents).car;
        const rest = Runtime.consPtr(contents).cdr;
        const etype = Runtime.consPtr(rest).car;
        const body = Runtime.consPtr(rest).cdr;
        if (dspec.isFixnum() and dspec.asFixnum() >= 0) {
            try dims.append(gpa, @intCast(dspec.asFixnum()));
        } else {
            if (!dspec.isList()) return b.typeFail(diag, loc, dspec, "LIST");
            var x = dspec;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
                const d = Runtime.consPtr(x).car;
                if (!d.isFixnum() or d.asFixnum() < 0) return b.typeFail(diag, loc, d, "INTEGER");
                try dims.append(gpa, @intCast(d.asFixnum()));
            }
            if (x != Value.nil) return b.typeFail(diag, loc, dspec, "LIST");
        }
        return b.makeReadArray(diag, loc, dims.items, body, isCharType(b.rt, etype));
    }

    /// 型の誤り（スレッドがあれば type-error。なければ reader-error）
    fn typeFail(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, datum: Value, type_name: []const u8) Error {
        const th = b.th orelse return fail(diag, loc, "要素の型が正しくありません");
        const rt = b.rt;
        const expected = if (rt.findSymbol(rt.cl, type_name)) |f| f.symbol else Value.nil;
        b.syncPosition();
        _ = th.typeError(datum, expected);
        return error.LispError;
    }

    /// 中身の長さと次元が合わない（スレッドがあれば simple-error。SBCL の make-array と同じ）
    fn lengthFail(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, datum: Value) Error {
        const message = "#A の中身の長さが次元と合いません";
        const th = b.th orelse return fail(diag, loc, message);
        b.syncPosition();
        _ = th.signal(.simple_error, message, datum, Value.unbound);
        return error.LispError;
    }

    /// シーケンスの長さ。#nA の軸の中身がシーケンスでなければ reader-error（axis が真）、ドット対で終わるリストは type-error
    fn readSeqLength(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, v: Value, axis: bool) Error!usize {
        if (v.isList()) {
            var n: usize = 0;
            var x = v;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) n += 1;
            if (x != Value.nil) return b.typeFail(diag, loc, x, "LIST");
            return n;
        }
        if (arrays.vectorView(v)) |view| return view.len;
        if (axis) return fail(diag, loc, "#nA の軸の中身がシーケンスではありません");
        return b.typeFail(diag, loc, v, "SEQUENCE");
    }

    /// 次元と、入れ子のシーケンスの中身から配列を作る（1次元なら単純ベクタか文字列。要素の型が T なら既定の要素は 0）
    fn makeReadArray(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, dims: []const usize, contents: Value, chars: bool) Error!Value {
        const rt = b.rt;
        var total: usize = 1;
        for (dims) |d| total = std.math.mul(usize, total, d) catch return fail(diag, loc, "#A の配列が大きすぎます");
        if (total > std.math.maxInt(u32)) return fail(diag, loc, "#A の配列が大きすぎます");
        const data = if (chars) try rt.makeStringFilled(total, 0) else try rt.makeVectorFilled(total, Value.fromFixnum(0));
        var base: usize = 0;
        try b.fillRead(diag, loc, data, dims, contents, &base, chars);
        if (dims.len == 1) return data;
        const a = try rt.makeArrayObject(dims, data, 0, 0);
        std.mem.doNotOptimizeAway(data);
        return a;
    }

    fn fillRead(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, data: Value, dims: []const usize, contents: Value, base: *usize, chars: bool) Error!void {
        if (dims.len == 0) {
            if (chars) {
                if (!contents.isChar()) return b.typeFail(diag, loc, contents, "CHARACTER");
                try b.rt.stringSetChar(data, base.*, contents.asChar());
            } else Runtime.vectorPtr(data).items()[base.*] = contents;
            base.* += 1;
            return;
        }
        if (!b.stackOk()) return diag.stackExhausted(loc);
        const n = try b.readSeqLength(diag, loc, contents, false);
        if (n != dims[0]) return b.lengthFail(diag, loc, contents);
        // リストは先頭からたどる（要素ごとに先頭から数え直すと二乗の時間になる。Codex のレビュー 0.3 #7）
        if (contents.isList()) {
            var x = contents;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) try b.fillRead(diag, loc, data, dims[1..], Runtime.consPtr(x).car, base, chars);
            return;
        }
        for (0..n) |i| try b.fillRead(diag, loc, data, dims[1..], arrays.seqElt(contents, i), base, chars);
    }

    fn labelsCell(b: *ValueBuilder) *Value {
        return b.labels_ptr orelse &b.labels;
    }

    fn labelEntry(b: *ValueBuilder, n: usize) ?Value {
        var x = b.labelsCell().*;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
            const e = Runtime.consPtr(x).car;
            if (Runtime.consPtr(e).car == Value.fromFixnum(@intCast(n))) return e;
        }
        return null;
    }

    /// 解決していない #n= のラベルがあるか（項目の値が、まだ仮の値のままのもの）
    fn hasPendingLabel(b: *ValueBuilder) bool {
        var x = b.labelsCell().*;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
            const e = Runtime.consPtr(Runtime.consPtr(x).car);
            if (e.car.isFixnum() and e.cdr.isCons() and Runtime.consPtr(e.cdr).car == Value.unbound) return true;
        }
        return false;
    }

    /// ラベルの表の中の、検査待ちの構造体の項目 (unbound . 構造体のリスト)。なければ null
    fn deferredEntry(b: *ValueBuilder) ?Value {
        var x = b.labelsCell().*;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
            const e = Runtime.consPtr(x).car;
            if (Runtime.consPtr(e).car == Value.unbound) return e;
        }
        return null;
    }

    /// #n=：ラベルの仮の値（後で読んだオブジェクトに置き換える一意の cons）を登録する
    pub fn labelDefine(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, n: usize) Error!Value {
        if (n > std.math.maxInt(i32)) return fail(diag, loc, "#n= の数が大きすぎます");
        if (b.labelEntry(n) != null) return fail(diag, loc, "同じ #n= のラベルが2回あります");
        const rt = b.rt;
        // 仮の値は car が unbound の cons（利用者のデータには現れないので、ほかの cons と区別できる。#S の値の中に
        // 仮の値があるかを containsPlaceholder が調べる。Codex のレビュー P26 1回目 #1）
        const ph = try rt.cons(Value.unbound, Value.nil);
        const e = try rt.cons(Value.fromFixnum(@intCast(n)), ph);
        const cell = b.labelsCell();
        cell.* = try rt.cons(e, cell.*);
        return ph;
    }

    /// #n= の後のオブジェクトを読み終えた：仮の値への参照をオブジェクトに置き換える
    pub fn labelFinish(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, n: usize, ph: Value, obj: Value) Error!Value {
        if (obj == ph) return fail(diag, loc, "#n= の直後に同じ #n# は置けません");
        const e = b.labelEntry(n).?;
        Runtime.consPtr(e).cdr = obj;
        // このラベルの仮の値を値として持つ、ほかのラベル（別名。#1=(#2=#1#) の #2）も、解決した値にする。しないと、
        // 後ろの #2# が仮の値を返し、読んだ結果に残る（SBCL 2.6.7 も内部の印が残る。Codex のレビュー P26 10回目 #2）
        {
            var l = b.labelsCell().*;
            while (l.isCons()) : (l = Runtime.consPtr(l).cdr) {
                const other = Runtime.consPtr(Runtime.consPtr(l).car);
                if (other.car.isFixnum() and other.cdr == ph) other.cdr = obj;
            }
        }
        // seen は、この解決の間に置き換えのために通ったもの（検査待ちの構造体が obj の中にあっても、たどり直さない）
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(b.rt.gpa);
        try patch(b.rt, obj, ph, obj, &seen);
        const th = b.th orelse return obj;
        const d = b.deferredEntry() orelse return obj;
        const f = if (b.rt.sys_check_structure == Value.nil) Value.nil else b.rt.symbolPtr(b.rt.sys_check_structure).function;
        // 型のエラーを通知する前に、ストリームの位置を読んだところまで進める（エラーの後、同じストリームの続きを読める。
        // Codex のレビュー P26 6回目 #2）
        b.syncPosition();
        // 型を検査せずに作った構造体（structure が、読み取り用の構築子で作ったもの）のうち、中に仮の値がなくなったものの、
        // スロットの型を確かめる。確かめる前に表から外す（エラーになっても、同じ構造体を確かめ直さない）。
        // 確かめるのは reader が #S で作った構造体だけ：reader macro が作った・書き換えた構造体（読んだ構造体の複製など）の
        // 型は、reader macro の責任とする（そこまで確かめる仕組みは、関係のない構造体を拒む・遅くなる問題を生んだので
        // やめた。Codex のレビュー P26 6〜8回目。tests/differential/impl-dependent.toml）
        // clean は、中に仮の値がないと分かったもの（検査待ちの構造体が同じ大きなデータを指していても、1 回しかたどらない）
        var clean: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer clean.deinit(b.rt.gpa);
        var prev: ?*@import("../values/object.zig").Cons = null;
        var x = Runtime.consPtr(d).cdr;
        while (x.isCons()) {
            const cell = Runtime.consPtr(x);
            const next = cell.cdr;
            const s = cell.car;
            // 検査待ちの構造体の中の仮の値も置き換える：reader macro が、読んだ構造体の代わりに複製や別の値を返すと、
            // 構造体は obj からたどれず、仮の値が残って確かめられないままになる（Codex のレビュー P26 5回目）
            try patch(b.rt, s, ph, obj, &seen);
            if (try containsPlaceholderMemo(b.rt, s, &clean)) {
                prev = cell;
                x = next;
                continue;
            }
            if (prev) |p| p.cdr = next else Runtime.consPtr(d).cdr = next;
            x = next;
            if (!f.isFunctionPointer()) continue;
            var argv: [1]Value = .{s};
            if (th.call(f, &argv) == Value.unwind) return error.LispError;
            th.mv_count = 1;
        }
        return obj;
    }

    /// #n#
    pub fn labelRef(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, n: usize) Error!Value {
        const e = b.labelEntry(n) orelse return fail(diag, loc, "#n# のラベルが定義されていません");
        return Runtime.consPtr(e).cdr;
    }

    pub fn integer(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, negative: bool, digits: []const u8, radix: u8) Error!Value {
        _ = diag;
        _ = loc;
        var acc: i64 = 0;
        var small = true;
        for (digits) |c| {
            const m = @mulWithOverflow(acc, @as(i64, radix));
            const s = @addWithOverflow(m[0], digitValue(c));
            if (m[1] != 0 or s[1] != 0) {
                small = false;
                break;
            }
            acc = s[0];
        }
        if (small) {
            const v = if (negative) -acc else acc;
            if (Value.fixnumFits(v)) return Value.fromFixnum(v);
        }
        var m = try std.math.big.int.Managed.init(b.rt.gpa);
        defer m.deinit();
        m.setString(radix, digits) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // 数字は number.parse が確かめている
        };
        if (negative) m.negate();
        return b.rt.makeInteger(m.toConst());
    }

    fn digitValue(c: u8) i64 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'z' => c - 'a' + 10,
            'A'...'Z' => c - 'A' + 10,
            else => unreachable,
        };
    }

    /// 比：約分して、分母が 1 なら整数にする。分母が 0 なら division-by-zero（SBCL 2.6.7 は reader-error）
    pub fn ratio(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, negative: bool, num: []const u8, den: []const u8, radix: u8) Error!Value {
        const big = std.math.big.int;
        const gpa = b.rt.gpa;
        var n = try big.Managed.init(gpa);
        defer n.deinit();
        var d = try big.Managed.init(gpa);
        defer d.deinit();
        n.setString(radix, num) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        d.setString(radix, den) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        if (d.eqlZero()) return fail(diag, loc, "比の分母が 0 です");
        if (negative) n.negate();
        var g = try big.Managed.init(gpa);
        defer g.deinit();
        try g.gcd(&n, &d);
        var q = try big.Managed.init(gpa);
        defer q.deinit();
        var r = try big.Managed.init(gpa);
        defer r.deinit();
        try q.divTrunc(&r, &n, &g);
        try n.copy(q.toConst());
        try q.divTrunc(&r, &d, &g);
        try d.copy(q.toConst());
        const nv = try b.rt.makeInteger(n.toConst());
        if (d.toConst().orderAgainstScalar(1) == .eq) return nv;
        // 分子の値（bignum なら確保したもの）は、分母の確保の間、この関数のスタックにあるので GC から守られる
        const dv = try b.rt.makeInteger(d.toConst());
        const v = try b.rt.makeRatioRaw(nv, dv);
        std.mem.doNotOptimizeAway(nv);
        return v;
    }

    pub fn float(b: *ValueBuilder, loc: SourceLoc, value: reader.number.Float) Error!Value {
        _ = loc;
        return switch (value) {
            .single => |f| Value.fromSingle(f),
            .double => |f| try b.rt.makeDouble(f),
        };
    }

    pub fn symbol(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, pkg: reader.PackageRef, name: []const u8) Error!Value {
        const rt = b.rt;
        return switch (pkg) {
            .current => try rt.intern(rt.currentPackage() orelse return fail(diag, loc, "*PACKAGE* の値がパッケージではありません"), name),
            .keyword => try rt.internKeyword(name),
            .uninterned => try rt.makeSymbol(name),
            .named => |n| blk: {
                const p = rt.findPackage(n.name) orelse (if (b.create_packages)
                    // ネイティブのプログラムが起動時に定数を読むとき：まだ作られていないパッケージは、一覧に入れない仮のパッケージにする
                    // （後で make-package・defpackage が同じ名前で作るときに登録する。Codex のレビュー P22 #1）
                    try rt.pendingPackage(n.name)
                else
                    return fail(diag, loc, "そのパッケージはありません"));
                if (n.external) {
                    const f = rt.findSymbol(p, name) orelse return fail(diag, loc, "そのパッケージにシンボルがありません");
                    if (f.status != .external) return fail(diag, loc, "そのシンボルは外部シンボルではありません（:: で指定してください）");
                    break :blk f.symbol;
                }
                break :blk try rt.intern(p, name);
            },
        };
    }

    /// ,@x / ,.x のフォーム（(zl-sys:unquote-splicing x)・(zl-sys:unquote-nsplicing x)）か。
    /// reader が、backquote の中のドットのすぐ後の ,@ / ,. を reader-error にするために使う
    pub fn isSplicing(b: *ValueBuilder, v: Value) bool {
        if (!v.isCons()) return false;
        const head = Runtime.consPtr(v).car;
        inline for (.{ "UNQUOTE-SPLICING", "UNQUOTE-NSPLICING" }) |name| {
            if (b.rt.findSymbol(b.rt.sys, name)) |f| if (head == f.symbol) return true;
        }
        return false;
    }

    pub fn nil(b: *ValueBuilder, loc: SourceLoc) Error!Value {
        _ = .{ b, loc };
        return Value.nil;
    }

    /// #P"..."：文字列をパス名にする（Phase 23）
    pub fn pathname(b: *ValueBuilder, diag: *Diagnostic, loc: SourceLoc, obj: Value) Error!Value {
        const pathnames = @import("../primitives/pathnames.zig");
        if (!(obj.isOther() and Runtime.kindOf(obj) == .string)) return fail(diag, loc, "#P の後には文字列が必要です");
        const text = try pathnames.stringUtf8(b.rt.gpa, obj);
        defer b.rt.gpa.free(text);
        return pathnames.parse(b.rt, text);
    }

    pub fn string(b: *ValueBuilder, loc: SourceLoc, utf8: []const u8) Error!Value {
        _ = loc;
        return b.rt.makeString(utf8);
    }

    pub fn character(b: *ValueBuilder, loc: SourceLoc, cp: u21) Error!Value {
        _ = .{ b, loc };
        return Value.fromChar(cp);
    }

    pub fn listBegin(b: *ValueBuilder, loc: SourceLoc) Error!List {
        _ = b;
        return .{ .start = loc };
    }

    pub fn listPush(b: *ValueBuilder, list: *List, item: Value) Error!void {
        const c = try b.rt.cons(item, Value.nil);
        if (list.head == Value.nil) {
            list.head = c;
        } else {
            Runtime.consPtr(list.last).cdr = c;
        }
        list.last = c;
        list.count += 1;
    }

    pub fn listEnd(b: *ValueBuilder, list: *List, tail: ?Value) Error!Value {
        if (b.source) |s| {
            if (list.head != Value.nil) try s.locations.put(b.rt.gpa, list.head, list.start);
        }
        if (tail) |t| {
            std.debug.assert(list.head != Value.nil);
            Runtime.consPtr(list.last).cdr = t;
        }
        return list.head;
    }

    pub fn vectorEnd(b: *ValueBuilder, list: *List) Error!Value {
        // 要素を Zig のヒープに写さず、ベクタを確保してからリストから直接埋める
        // （写した先は GC が走査しないため。§3.5）
        return b.rt.makeVectorFromList(list.head, list.count);
    }
};

/// 要素の型が文字か（character・base-char・standard-char。それ以外は T に格上げする。make-array と同じ）
fn isCharType(rt: *Runtime, t: Value) bool {
    for ([_][]const u8{ "CHARACTER", "BASE-CHAR", "STANDARD-CHAR" }) |n| {
        if (rt.findSymbol(rt.cl, n)) |f| if (f.symbol == t) return true;
    }
    return false;
}

/// obj の中（cons・単純ベクタ・配列の要素・構造体のスロット）の ph を val に置き換える。循環していてもよい
/// （seen に入っているもの・一度通ったものは見ない。同じ ph の置き換えを続けて行うときは、同じ seen を渡す）
fn patch(rt: *Runtime, obj: Value, ph: Value, val: Value, seen: *std.AutoHashMapUnmanaged(u64, void)) Error!void {
    const gpa = rt.gpa;
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, obj);
    while (stack.pop()) |x| {
        if (!(x.isCons() or (x.isOther() and (Runtime.kindOf(x) == .simple_vector or Runtime.kindOf(x) == .array or Runtime.kindOf(x) == .structure)))) continue;
        const g = try seen.getOrPut(gpa, x.raw());
        if (g.found_existing) continue;
        if (x.isCons()) {
            const c = Runtime.consPtr(x);
            if (c.car == ph) c.car = val else try stack.append(gpa, c.car);
            if (c.cdr == ph) c.cdr = val else try stack.append(gpa, c.cdr);
        } else if (Runtime.kindOf(x) == .simple_vector) {
            for (Runtime.vectorPtr(x).items()) |*it| {
                if (it.* == ph) it.* = val else try stack.append(gpa, it.*);
            }
        } else if (Runtime.kindOf(x) == .structure) {
            // 構造体（Phase 26）：#1=#S(node :next #1#) のように、スロットに仮の値が入っている
            const object = @import("../values/object.zig");
            const s: *object.Structure = @ptrCast(@alignCast(x.pointer()));
            for (s.slots()) |*it| {
                if (it.* == ph) it.* = val else try stack.append(gpa, it.*);
            }
        } else {
            const object = @import("../values/object.zig");
            const a: *object.Array = @ptrCast(@alignCast(x.pointer()));
            if (Runtime.kindOf(a.data) == .simple_vector) try stack.append(gpa, a.data);
        }
    }
}

/// obj の中（cons・単純ベクタ・配列の要素・構造体のスロット）に、#n= の仮の値（car が unbound の cons。labelDefine）が
/// あるか。循環していてもよい
/// limit 個より多くのオブジェクトを通ったら、調べきれないとして null を返す
fn containsPlaceholderLimited(rt: *Runtime, obj: Value, limit: usize) Error!?bool {
    const gpa = rt.gpa;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(gpa);
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, obj);
    while (stack.pop()) |x| {
        if (x.isCons()) {
            const c = Runtime.consPtr(x);
            if (c.car == Value.unbound) return true;
            const g = try seen.getOrPut(gpa, x.raw());
            if (g.found_existing) continue;
            if (seen.count() > limit) return null;
            try stack.append(gpa, c.car);
            try stack.append(gpa, c.cdr);
            continue;
        }
        if (!x.isOther() or x == Value.nil) continue;
        const kind = Runtime.kindOf(x) orelse continue;
        if (kind != .simple_vector and kind != .array and kind != .structure) continue;
        const g = try seen.getOrPut(gpa, x.raw());
        if (g.found_existing) continue;
        if (seen.count() > limit) return null;
        const object = @import("../values/object.zig");
        switch (kind) {
            .simple_vector => try stack.appendSlice(gpa, Runtime.vectorPtr(x).items()),
            .structure => try stack.appendSlice(gpa, @as(*object.Structure, @ptrCast(@alignCast(x.pointer()))).slots()),
            else => {
                const a: *object.Array = @ptrCast(@alignCast(x.pointer()));
                if (Runtime.kindOf(a.data) == .simple_vector) try stack.append(gpa, a.data);
            },
        }
    }
    return false;
}

/// containsPlaceholder と同じだが、clean（中に仮の値がないと分かったもの）を覚えて使い回す。仮の値がなければ、
/// 今回通ったものを clean に足す。あれば、今回足した分を clean から外す（調べ終えていないので）
fn containsPlaceholderMemo(rt: *Runtime, obj: Value, clean: *std.AutoHashMapUnmanaged(u64, void)) Error!bool {
    const gpa = rt.gpa;
    var added: std.ArrayList(u64) = .empty;
    defer added.deinit(gpa);
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, obj);
    var found = false;
    while (stack.pop()) |x| {
        if (x.isCons()) {
            const c = Runtime.consPtr(x);
            if (c.car == Value.unbound) {
                found = true;
                break;
            }
            const g = try clean.getOrPut(gpa, x.raw());
            if (g.found_existing) continue;
            try added.append(gpa, x.raw());
            try stack.append(gpa, c.car);
            try stack.append(gpa, c.cdr);
            continue;
        }
        if (!x.isOther() or x == Value.nil) continue;
        const kind = Runtime.kindOf(x) orelse continue;
        if (kind != .simple_vector and kind != .array and kind != .structure) continue;
        const g = try clean.getOrPut(gpa, x.raw());
        if (g.found_existing) continue;
        try added.append(gpa, x.raw());
        const object = @import("../values/object.zig");
        switch (kind) {
            .simple_vector => try stack.appendSlice(gpa, Runtime.vectorPtr(x).items()),
            .structure => try stack.appendSlice(gpa, @as(*object.Structure, @ptrCast(@alignCast(x.pointer()))).slots()),
            else => {
                const a: *object.Array = @ptrCast(@alignCast(x.pointer()));
                if (Runtime.kindOf(a.data) == .simple_vector) try stack.append(gpa, a.data);
            },
        }
    }
    if (found) for (added.items) |k| {
        _ = clean.remove(k);
    };
    return found;
}

/// テキストから全てのデータを読み、読んだ順のリスト（Lisp の値）で返す（試験用）。
/// 読んでいる間は、それまでに読んだデータを明示的なルートに登録しておく（Zig のヒープには置かない：§3.5）。
/// 返したリストは、呼び出し側が生かしておくこと（ネイティブのスタックにある値は GC のルートになる）。
pub fn readAll(rt: *Runtime, gpa: std.mem.Allocator, text: []const u8, diag: *Diagnostic) Error!Value {
    var src = reader.Source.init(text, 0);
    var b: ValueBuilder = .{ .rt = rt };
    var r = reader.Reader(ValueBuilder).init(gpa, &src, &b, .{});
    defer r.deinit();
    const root = try rt.roots.register(Value.nil);
    defer _ = rt.roots.unregister(root);
    var last = Value.nil;
    while (true) {
        const v = r.read() catch |err| {
            diag.* = r.diagnostic;
            return err;
        } orelse break;
        const c = try rt.cons(v, Value.nil);
        if (last == Value.nil) {
            _ = rt.roots.set(root, c);
        } else {
            Runtime.consPtr(last).cdr = c;
        }
        last = c;
    }
    return rt.roots.get(root).?;
}

const testing = std.testing;

test "feature expressions use the current symbol list and restore the reader package" {
    const rt = try Runtime.create(testing.allocator);
    defer rt.destroy();
    var diag: Diagnostic = .{};
    const cell = rt.symbolPtr(rt.syms.@"*features*");
    var defaults = cell.value;
    for (reader.features.default) |name| {
        try testing.expect(defaults.isCons());
        try testing.expectEqual(try rt.internKeyword(name), Runtime.consPtr(defaults).car);
        defaults = Runtime.consPtr(defaults).cdr;
    }
    try testing.expectEqual(Value.nil, defaults);
    const x = try rt.intern(rt.cl_user, "X");
    cell.value = try rt.cons(x, Value.nil);
    const items = try readAll(rt, rt.gpa, "#+x bad #+(:and cl-user::x (not x)) x #+zilisp bad", &diag);
    try testing.expectEqual(x, Runtime.consPtr(items).car);
    try testing.expectEqual(Value.nil, Runtime.consPtr(items).cdr);
    try testing.expectError(error.ReaderError, readAll(rt, rt.gpa, "#+unknown-pkg::x x", &diag));
    try testing.expectEqual(rt.cl_user, rt.currentPackage().?);
    try testing.expectError(error.ReaderError, readAll(rt, rt.gpa, "#+(#:and x) x", &diag));
    Runtime.consPtr(cell.value).cdr = cell.value;
    try testing.expectError(error.ReaderError, readAll(rt, rt.gpa, "#+x x", &diag));
    cell.value = Value.fromFixnum(5);
    try testing.expectError(error.ReaderError, readAll(rt, rt.gpa, "#+(and) x", &diag));
}

test "vectors and lists of heap objects survive collection during reading (gc stress)" {
    const rt = try Runtime.create(testing.allocator);
    defer rt.destroy();
    // 走査の上端はこの関数のフレーム。値を扱う本体は inline 展開しない別の関数で行う（gc.zig の withRuntime と同じ）
    rt.stack_top = @frameAddress();
    try @call(.never_inline, readVectorsUnderStress, .{rt});
}

fn readVectorsUnderStress(rt: *Runtime) !void {
    rt.heap.stress = true;
    defer rt.heap.stress = false;
    var diag: Diagnostic = .{};
    const text = "#(\"a\" #:b (c \"d\") 1.5d0 #(\"e\")) (\"f\" #:g) \"h\"";
    var x = try readAll(rt, testing.allocator, text, &diag);
    rt.heap.stress = false;
    rt.collect();
    rt.heap.finishSweep();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const printer = @import("../printer/printer.zig");
    while (x != Value.nil) : (x = Runtime.consPtr(x).cdr) {
        try printer.prin1(rt, &out.writer, Runtime.consPtr(x).car);
        try out.writer.writeByte(' ');
    }
    try testing.expectEqualStrings("#(\"a\" #:B (C \"d\") 1.5d0 #(\"e\")) (\"f\" #:G) \"h\" ", out.written());
}

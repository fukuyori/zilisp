//! Resolver：フォーム（Value）から Core IR を作る（詳細設計 §5.1）。
//! 名前解決、捕捉（captured）と代入（assigned）の計算、特殊演算子の解釈を行う。
//!
//! Phase 08 の範囲
//!   特殊演算子：quote if progn let let*（Phase 09）setq function、および lambda（CL ではマクロ）
//!   関数の呼び出し、((lambda ...) ...)、CL の一部の関数の高速経路（ir.Prim）
//! 範囲外のものは、明示的なエラーにする（基本設計 §3.1）。
//!   ほかの特殊演算子・マクロ（Phase 15〜）、&optional などのラムダリストキーワード（Phase 17）
//! 特殊変数（Phase 14）：defvar・defparameter で宣言したシンボル、special 宣言した変数の束縛は動的束縛にする。
//!   範囲の中の特殊変数は、special の印の付いた Var で表し、参照・代入は global_ref・global_set にする
//! 宣言は ignore・ignorable・type・ftype・optimize・inline・notinline・dynamic-extent と型名による宣言を
//! 受け付けて無視する（CLHS 3.3.1：これらを無視しても意味は変わらない）。

const std = @import("std");
const Value = @import("../values/value.zig").Value;
const object = @import("../values/object.zig");
const SymbolFlags = object.SymbolFlags;
const runtime = @import("../runtime/runtime.zig");
const Runtime = runtime.Runtime;
const thread_mod = @import("../runtime/thread.zig");
const Thread = thread_mod.Thread;
const ErrorKind = thread_mod.ErrorKind;
const ir = @import("ir.zig");
const macros = @import("macros.zig");
const eql2 = @import("../primitives/lists.zig").eql2;
const codegen = @import("codegen.zig");
const Node = ir.Node;
const Var = ir.Var;
const Lambda = ir.Lambda;

pub const Error = error{ LispError, OutOfMemory };

/// inline・notinline の宣言（§5.3：尊重する）
const InlineDecl = struct { sym: Value, notinline: bool, setf: bool = false };

/// 本体の先頭の宣言のうち、意味に影響するもの
const Decls = struct {
    inlines: std.ArrayList(InlineDecl) = .empty,
    /// special 宣言した名前
    specials: std.ArrayList(Value) = .empty,

    fn isSpecial(d: *const Decls, name: Value) bool {
        for (d.specials.items) |n| if (n == name) return true;
        return false;
    }
};

/// 局所関数（flet・labels）の束縛。関数の値は、名前の見えない局所変数 v に入れる
const FnBinding = struct { name: Value, v: *Var };

/// block の名前の束縛（Phase 18）
const BlockBinding = struct { name: Value, blk: *ir.Block };

/// tagbody のタグの束縛（Phase 19）
const TagBinding = struct { name: Value, tb: *ir.Tagbody, index: u32 };

/// レキシカルな範囲（let・lambda・flet・labels ごとに1つ）
const expansion_api = @import("../primitives/macros.zig");
const MacroBinding = struct { name: Value, expansion: Value };

pub const Scope = struct {
    macros: []const MacroBinding = &.{},
    symbols: []const MacroBinding = &.{},

    parent: ?*const Scope,
    lambda: *Lambda,
    vars: []const *Var,
    /// 関数の名前空間の束縛（flet・labels）
    fns: []const FnBinding = &.{},
    /// この範囲の本体の先頭で宣言された inline・notinline（後のものが優先）
    inline_decls: []const InlineDecl = &.{},
    /// block の名前（Phase 18）
    blocks: []const BlockBinding = &.{},
    /// tagbody のタグ（Phase 19）
    tags: []const TagBinding = &.{},
    /// unwind-protect の保護したフォーム・cleanup の範囲。この範囲の外の block への return-from は、
    /// 実行時の脱出にする（cleanup の実行と、止まっている脱出の取り消しを、ランタイムで行うため）
    barrier: bool = false,

    pub fn hasBindings(scope: *const Scope) bool {
        var current: ?*const Scope = scope;
        while (current) |sc| : (current = sc.parent) {
            if (sc.vars.len + sc.fns.len + sc.macros.len + sc.symbols.len != 0) return true;
        }
        return false;
    }

    // null は大域へ続く。unbound は局所の変数・関数が外側の展開を隠す。
    pub fn binding(scope: *const Scope, name: Value, symbol: bool) ?Value {
        var current: ?*const Scope = scope;
        while (current) |sc| : (current = sc.parent) {
            for (if (symbol) sc.symbols else sc.macros) |m| if (m.name == name) return m.expansion;
            if (symbol) {
                for (sc.vars) |v| if (v.name == name) return Value.unbound;
            } else {
                for (sc.fns) |f| if (f.name == name) return Value.unbound;
            }
        }
        return null;
    }

    /// 関数 sym が notinline と宣言されているか（内側の範囲の宣言が優先）
    fn isNotinline(scope: *const Scope, rt: *Runtime, sym: Value) bool {
        return scope.notinlineName(rt, sym, false);
    }

    fn notinlineName(scope: *const Scope, rt: *Runtime, sym: Value, setf: bool) bool {
        var s: ?*const Scope = scope;
        while (s) |sc| : (s = sc.parent) {
            var i = sc.inline_decls.len;
            while (i > 0) : (i -= 1) {
                if (sc.inline_decls[i - 1].sym == sym and sc.inline_decls[i - 1].setf == setf) return sc.inline_decls[i - 1].notinline;
            }
        }
        if (setf) return expansion_api.property(rt, sym, "%SETF-NOTINLINE") == rt.t;
        return rt.symbolPtr(sym).hasFlag(SymbolFlags.notinline);
    }
};

pub const Resolver = struct {
    th: *Thread,
    rt: *Runtime,
    arena: std.mem.Allocator,
    /// マクロの展開結果と、Resolver が作ったフォームを GC から守る（§5.4）
    pins: *codegen.Pins,
    /// 今から解決するフォームがトップレベルのフォームか（CLHS 3.2.3.1：トップレベルの progn の中のフォームもトップレベル）
    at_toplevel: bool = false,
    outer_scope: ?*const Scope = null,
    /// ファイル全体を先にコンパイルする（compile-file の意味。ネイティブバックエンド）。偽なら eval の意味（VM）。
    /// eval-when の扱いが変わる（CLHS 3.2.3.1）
    compile_file: bool = false,
    in_function: bool = false,
    compiled_context: bool = false,
    // 外側の変数・脱出先・中間の lambda に加えた変更も、フォームを捨てるときに戻す。
    undo: std.ArrayList(Undo) = .empty,
    load_values: std.ArrayList(LoadValue) = .empty,
    load_initializer: ?*Lambda = null,

    const Undo = union(enum) { flag: *bool, capture: *Lambda };
    const LoadValue = struct { variable: *Var, init: *Node };

    fn mark(r: *Resolver, flag: *bool) Error!void {
        if (flag.*) return;
        try r.undo.append(r.arena, .{ .flag = flag });
        flag.* = true;
    }

    pub fn init(th: *Thread, arena: std.mem.Allocator, pins: *codegen.Pins) Resolver {
        return .{ .th = th, .rt = th.rt, .arena = arena, .pins = pins };
    }

    /// 形の誤り（program-error）
    pub fn failForm(r: *Resolver, message: []const u8, datum: Value) Error {
        return r.fail(.program_error, message, datum);
    }

    fn fail(r: *Resolver, kind: ErrorKind, message: []const u8, datum: Value) Error {
        if (r.in_function and kind != .unimplemented and kind != .storage_condition) {
            // 実行時の handler にコンパイル中の構文エラーを渡さない。
            r.th.fault = .lisp_error;
            r.th.err = .{ .kind = kind, .message = message, .datum = datum };
        } else _ = r.th.signal(kind, message, datum, Value.unbound);
        return error.LispError;
    }

    fn node(r: *Resolver, kind: Node.Kind) Error!*Node {
        const n = try r.arena.create(Node);
        n.* = .{ .kind = kind };
        return n;
    }

    /// トップレベルのフォームを、引数のない lambda の本体として解決する
    pub fn toplevel(r: *Resolver, form: Value) Error!*Lambda {
        const l = try r.arena.create(Lambda);
        l.* = .{ .parent = null };
        const scope: Scope = .{ .parent = r.outer_scope, .lambda = l, .vars = &.{} };
        r.at_toplevel = true;
        l.body = try r.resolve(form, &scope);
        r.at_toplevel = false;
        assignBlockTokens(l);
        return l;
    }

    // トップレベルの各フォームの直前に初期値を計算し、closure から共有する。
    // 同じ progn・locally の中で、それより前の定義を参照できるようにする。
    fn withLoadValues(r: *Resolver, l: *Lambda, body: *Node, start: usize) Error!*Node {
        var result = body;
        while (r.load_values.items.len > start) {
            const item = r.load_values.pop().?;
            item.variable.slot = l.newSlotAtEnd();
            const vars = try r.arena.alloc(*Var, 1);
            const inits = try r.arena.alloc(*Node, 1);
            vars[0] = item.variable;
            inits[0] = item.init;
            result = try r.node(.{ .let_ = .{ .vars = vars, .inits = inits, .body = result } });
        }
        return result;
    }

    /// 脱出先のエントリが要る block の識別子に、局所変数の番号を割り当てる（本体を解決した後。
    /// どの block が実行時の脱出の脱出先になるかは、本体の中の return-from をすべて見るまで分からないため。
    /// 番号は他の変数と重ならないよう、使っている番号の後ろに加える）
    fn assignBlockTokens(l: *Lambda) void {
        for (l.blocks.items) |b| {
            if (b.needs_entry) b.token.slot = l.newSlotAtEnd();
        }
        for (l.tagbodies.items) |t| {
            if (t.needs_entry) {
                t.token.slot = l.newSlotAtEnd();
                t.index_slot = l.newSlotAtEnd();
            }
        }
    }

    // ------------------------------------------------------------------
    // 補助

    fn isSymbol(v: Value) bool {
        return v == Value.nil or (v.isOther() and Runtime.kindOf(v) == .symbol);
    }

    /// 真リストを配列にする。ドット対で終わるリストはエラー
    fn listItems(r: *Resolver, list: Value, what: []const u8) Error![]Value {
        var items: std.ArrayList(Value) = .empty;
        var x = list;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
            try items.append(r.arena, Runtime.consPtr(x).car);
        }
        if (x != Value.nil) return r.fail(.program_error, what, list);
        return items.items;
    }

    /// 局所関数を探す（内側の束縛が優先。同じ flet に同じ名前が2つあれば後のもの）
    fn lookupFn(scope: *const Scope, name: Value) ?*Var {
        var s: ?*const Scope = scope;
        while (s) |sc| : (s = sc.parent) {
            for (sc.macros) |m| if (m.name == name) return null;
            var i = sc.fns.len;
            while (i > 0) : (i -= 1) {
                if (sc.fns[i - 1].name == name) return sc.fns[i - 1].v;
            }
        }
        return null;
    }

    fn lookup(scope: *const Scope, name: Value, expansion: *Value) ?*Var {
        var s: ?*const Scope = scope;
        while (s) |sc| : (s = sc.parent) {
            for (sc.symbols) |m| if (m.name == name) {
                expansion.* = m.expansion;
                return null;
            };
            var i = sc.vars.len;
            while (i > 0) : (i -= 1) {
                if (sc.vars[i - 1].name == name) return sc.vars[i - 1];
            }
        }
        return null;
    }

    /// 変数 v を、lambda `from` の中から参照する。外側の lambda の変数なら、途中の lambda すべてに捕捉を登録する
    fn reference(r: *Resolver, v: *Var, from: *Lambda) Error!void {
        if (v.owner == from) return;
        // 別の Resolver の字句束縛は外側のマクロを隠すが、展開関数から捕捉できない。
        if (r.outer_scope != null) {
            var owner = from.parent;
            while (owner) |lam| : (owner = lam.parent) if (lam == v.owner) break;
            if (owner == null) return r.failForm("展開時に外側の局所変数・局所関数は参照できません", v.name);
        }
        try r.mark(&v.captured);
        var l: ?*Lambda = from;
        while (l) |lam| : (l = lam.parent) {
            if (lam == v.owner) break;
            if (lam.captureIndex(v) == null) {
                try lam.captures.append(r.arena, v);
                try r.undo.append(r.arena, .{ .capture = lam });
            }
        }
    }

    /// 束縛する変数の名前を検査する（引数・let の変数）
    fn checkBindable(r: *Resolver, name: Value) Error!void {
        if (!isSymbol(name)) return r.fail(.program_error, "変数の名前はシンボルでなければなりません", name);
        const s = r.rt.symbolPtr(name);
        if (name == Value.nil or s.hasFlag(SymbolFlags.constant) or s.hasFlag(SymbolFlags.keyword))
            return r.fail(.program_error, "定数は束縛できません", name);
    }

    /// 束縛を動的束縛にするか（defvar などで特殊変数と宣言したシンボル、または束縛の special 宣言がある）
    fn bindsSpecially(r: *Resolver, name: Value, decls: *const Decls) bool {
        return r.rt.symbolPtr(name).hasFlag(SymbolFlags.special) or decls.isSpecial(name);
    }

    fn specialVar(r: *Resolver, name: Value, l: *Lambda) Error!*Var {
        const v = try r.arena.create(Var);
        v.* = .{ .name = name, .owner = l, .slot = 0, .special = true };
        return v;
    }

    /// 範囲の変数の一覧：束縛した変数と、束縛しない名前の special 宣言（自由な宣言：その範囲で参照を特殊変数にする）
    fn scopeVars(r: *Resolver, bound: []*Var, decls: *const Decls, l: *Lambda) Error![]*Var {
        var list: std.ArrayList(*Var) = .empty;
        try list.appendSlice(r.arena, bound);
        outer: for (decls.specials.items) |name| {
            for (bound) |v| if (v.name == name) continue :outer;
            try list.append(r.arena, try r.specialVar(name, l));
        }
        return list.items;
    }

    fn isLambdaListKeyword(r: *Resolver, v: Value) bool {
        const y = r.rt.syms;
        inline for (.{ "&optional", "&rest", "&key", "&aux", "&body", "&whole", "&environment", "&allow-other-keys" }) |f| {
            if (v == @field(y, f)) return true;
        }
        return false;
    }

    /// 本体の先頭の宣言（と、許す場合は説明文字列1つ）を読み飛ばし、残りのフォームを返す（CLHS 3.4.11）。
    /// 説明文字列は、後ろにフォームがある場合だけ説明文字列とみなす（最後のフォームなら値）。2つ目の文字列は本体のフォーム。
    /// inline・notinline の宣言は decls に加える
    fn parseBody(r: *Resolver, forms: []Value, allow_doc: bool, decls: *Decls) Error![]Value {
        var i: usize = 0;
        var doc_seen = false;
        while (i < forms.len) : (i += 1) {
            const f = forms[i];
            if (allow_doc and !doc_seen and f.isOther() and Runtime.kindOf(f) == .string and i + 1 < forms.len) {
                doc_seen = true;
                continue;
            }
            if (!(f.isCons() and Runtime.consPtr(f).car == r.rt.syms.declare)) break;
            const specs = try r.listItems(Runtime.consPtr(f).cdr, "宣言の形が正しくありません");
            for (specs) |spec| try r.checkDeclaration(spec, decls);
        }
        return forms[i..];
    }

    fn checkDeclaration(r: *Resolver, spec: Value, decls: *Decls) Error!void {
        if (!spec.isCons()) return r.fail(.program_error, "宣言の形が正しくありません", spec);
        const y = r.rt.syms;
        const id = Runtime.consPtr(spec).car;
        if (id == y.special) {
            const names = try r.listItems(Runtime.consPtr(spec).cdr, "宣言の形が正しくありません");
            for (names) |n| {
                try r.checkBindable(n);
                try decls.specials.append(r.arena, n);
            }
            return;
        }
        if (id == y.@"inline" or id == y.notinline) {
            const names = try r.listItems(Runtime.consPtr(spec).cdr, "宣言の形が正しくありません");
            for (names) |n| {
                if (r.setfName(n)) |sym| try decls.inlines.append(r.arena, .{ .sym = sym, .notinline = id == y.notinline, .setf = true });
                if (isSymbol(n)) try decls.inlines.append(r.arena, .{ .sym = n, .notinline = id == y.notinline });
            }
        }
        // ignore・ignorable・type・ftype・optimize・dynamic-extent、型名による宣言は無視する
        // （CLHS 3.3.1：無視しても意味は変わらない）
    }

    // ------------------------------------------------------------------
    // 解決

    fn resolve(r: *Resolver, form: Value, scope: *const Scope) Error!*Node {
        if (form.isCons()) {
            const l = scope.lambda;
            const outer = r.in_function;
            r.in_function = l.parent != null;
            defer r.in_function = outer;
            const source = r.th.compiler_source;
            const old_loc = if (source) |s| s.loc else null;
            if (source) |s| s.loc = s.locations.get(form) orelse s.loc;
            defer if (source) |s| {
                s.loc = old_loc.?;
            };
            if (r.at_toplevel and r.compile_file) {
                const start = r.load_values.items.len;
                const body = try r.resolveCompound(form, scope);
                return r.withLoadValues(l, body, start);
            }
            if (!r.in_function or l == r.load_initializer) return r.resolveCompound(form, scope);

            const undo = r.undo.items.len;
            const loads = r.load_values.items.len;
            const blocks = l.blocks.items.len;
            const tags = l.tagbodies.items.len;
            const next = l.next_slot;
            const locals = l.nlocals;
            const pins = r.rt.roots.get(r.pins.handle).?;
            const top = r.at_toplevel;
            return r.resolveCompound(form, scope) catch |err| {
                if (err != error.LispError or !r.canDefer()) return err;
                while (r.undo.items.len > undo) switch (r.undo.pop().?) {
                    .flag => |flag| flag.* = false,
                    .capture => |lam| _ = lam.captures.pop(),
                };
                r.load_values.items.len = loads;
                l.blocks.items.len = blocks;
                l.tagbodies.items.len = tags;
                l.next_slot = next;
                l.nlocals = locals;
                r.at_toplevel = top;
                _ = r.rt.roots.set(r.pins.handle, pins);
                return r.compiledError(form);
            };
        }
        if (isSymbol(form)) return r.resolveSymbol(form, scope);
        // 自己評価するオブジェクト（数、文字、文字列、ベクタなど）
        return r.node(.{ .constant = form });
    }

    fn canDefer(r: *Resolver) bool {
        const th = r.th;
        if (th.fault != .lisp_error or th.exit_code != null) return false;
        const e = th.err;
        return switch (e.kind) {
            .storage_condition, .unimplemented => false,
            .condition => @import("../primitives/types.zig").recordTypep(e.datum, r.rt.findSymbol(r.rt.cl, "ERROR").?.symbol),
            .undefined_function, .unbound_variable => !(e.datum.isOther() and Runtime.kindOf(e.datum) == .symbol and
                r.rt.symbolPtr(e.datum).package == r.rt.cl.obj and
                r.rt.symbolPtr(e.datum).hasFlag(if (e.kind == .undefined_function) SymbolFlags.unimplemented else SymbolFlags.special)),
            else => true,
        };
    }

    fn compiledError(r: *Resolver, form: Value) Error!*Node {
        var buf: std.Io.Writer.Allocating = .init(r.arena);
        const w = &buf.writer;
        @import("../printer/printer.zig").prin1(r.rt, w, form) catch return error.OutOfMemory;
        w.writeAll(": ") catch return error.OutOfMemory;
        r.th.writeError(w) catch return error.OutOfMemory;
        // clearError はトップレベル専用。eval の呼び出し元の脱出先や cleanup は残す。
        r.th.fault = .none;
        r.th.err = .{};
        r.th.backtrace_len = 0;
        r.th.backtrace_depth = 0;
        var fallback: Thread.CompilerSource = .{};
        const s = r.th.compiler_source orelse &fallback;
        if (r.th.compiler_source == null or !(try s.reported.getOrPut(r.rt.gpa, form)).found_existing)
            std.debug.print("{s}:{d}:{d}: caught ERROR: {s}\n", .{ s.path, s.loc.line, s.loc.col, buf.written() });
        const report = try r.rt.makeString(buf.written());
        try r.pins.pin(report);
        const args = try r.arena.alloc(*Node, 1);
        args[0] = try r.node(.{ .constant = report });
        return r.node(.{ .call_global = .{ .sym = try r.rt.intern(r.rt.sys, "%COMPILED-ERROR"), .args = args } });
    }

    fn loadTimeValue(r: *Resolver, expr: Value, scope: *const Scope) Error!*Node {
        if (!r.compile_file) {
            const depth = r.th.binding_depth;
            try r.bindCompilerHandlers();
            defer r.th.unbindTo(depth);
            const value = @import("eval.zig").eval(r.th, expr);
            if (value == Value.unwind) return error.LispError;
            try r.pins.pin(value);
            return r.node(.{ .constant = value });
        }
        // 字句環境は空。入れ子の load-time-value も先に登録する。
        var top = scope.lambda;
        while (top.parent) |parent| top = parent;
        const initializer = try r.arena.create(Lambda);
        initializer.* = .{ .parent = top };
        const empty: Scope = .{ .lambda = initializer, .parent = null, .vars = &.{} };
        const previous = r.load_initializer;
        r.load_initializer = initializer;
        defer r.load_initializer = previous;
        initializer.body = try r.resolve(expr, &empty);
        assignBlockTokens(initializer);
        const call = try r.node(.{ .call = .{ .callee = try r.node(.{ .lambda = initializer }), .args = &.{} } });
        const variable = try r.arena.create(Var);
        variable.* = .{ .name = Value.unbound, .owner = top, .slot = ir.no_slot };
        try r.load_values.append(r.arena, .{ .variable = variable, .init = call });
        try r.reference(variable, scope.lambda);
        return r.node(.{ .lex_ref = variable });
    }

    fn resolveSymbol(r: *Resolver, sym: Value, scope: *const Scope) Error!*Node {
        if (sym == Value.nil) return r.node(.{ .constant = Value.nil });
        const s = r.rt.symbolPtr(sym);
        if (s.hasFlag(SymbolFlags.keyword)) return r.node(.{ .constant = sym });
        if (s.hasFlag(SymbolFlags.constant) and s.value != Value.unbound) return r.node(.{ .constant = s.value });
        if (!s.hasFlag(SymbolFlags.special)) {
            var expansion = Value.unbound;
            if (lookup(scope, sym, &expansion)) |v| {
                if (!v.special) {
                    try r.reference(v, scope.lambda);
                    if (v.owner.macro_env == v) v.owner.reads_env = true;
                    return r.node(.{ .lex_ref = v });
                }
            } else {
                if (expansion == Value.unbound and s.hasFlag(SymbolFlags.global_symbol_macro))
                    expansion = expansion_api.property(r.rt, sym, "%SYMBOL-MACRO");
                if (expansion != Value.unbound)
                    return r.resolve(try r.macroexpand(sym, expansion, scope), scope);
            }
        }
        // 特殊変数（範囲の中の special 宣言を含む）、または宣言のない自由変数（大域の値。SBCL と同じく特殊変数として参照する）
        return r.node(.{ .global_ref = sym });
    }

    fn resolveBody(r: *Resolver, forms: []const Value, scope: *const Scope) Error!*Node {
        if (forms.len == 1) return r.resolve(forms[0], scope);
        const nodes = try r.arena.alloc(*Node, forms.len);
        for (forms, 0..) |f, i| nodes[i] = try r.resolve(f, scope);
        return r.node(.{ .progn = nodes });
    }

    fn resolveCompound(r: *Resolver, form: Value, scope: *const Scope) Error!*Node {
        // トップレベルかどうかは、このフォームだけに効く（引数・本体のフォームはトップレベルではない）
        const toplevel_form = r.at_toplevel;
        r.at_toplevel = false;
        const head = Runtime.consPtr(form).car;
        const args = try r.listItems(Runtime.consPtr(form).cdr, "フォームがドット対で終わっています");
        const y = r.rt.syms;

        const compiled = r.compiled_context;
        defer r.compiled_context = compiled;
        // SBCL の eval でも字句束縛を含むフォームはコンパイル対象になる。
        if (head == y.let or head == y.@"let*" or head == y.flet or head == y.labels or head == y.@"multiple-value-bind")
            r.compiled_context = true;
        if (isSymbol(head)) {
            if (head == y.quote) {
                if (args.len != 1) return r.fail(.program_error, "QUOTE の引数は1つです", form);
                return r.node(.{ .constant = args[0] });
            }
            if (head == y.@"if") {
                if (args.len < 2 or args.len > 3) return r.fail(.program_error, "IF の引数は2つか3つです", form);
                return r.node(.{ .if_ = .{
                    .cond = try r.resolve(args[0], scope),
                    .then = try r.resolve(args[1], scope),
                    .else_ = if (args.len == 3) try r.resolve(args[2], scope) else try r.node(.{ .constant = Value.nil }),
                } });
            }
            if (head == y.the) {
                if (args.len != 2) return r.failForm("THE の引数は型と式です", form);
                const call_args = try r.arena.alloc(*Node, 2);
                call_args[0] = try r.node(.{ .constant = args[0] });
                call_args[1] = try r.node(.{ .mv_list = try r.resolve(args[1], scope) });
                return r.node(.{ .call_global = .{ .sym = try r.rt.intern(r.rt.sys, "%THE"), .args = call_args } });
            }
            if (head == y.@"load-time-value") {
                if (args.len < 1 or args.len > 2) return r.failForm("LOAD-TIME-VALUE の引数は1つか2つです", form);
                return r.loadTimeValue(args[0], scope);
            }
            if (head == y.macrolet or head == y.@"symbol-macrolet") {
                if (args.len == 0) return r.failForm("局所マクロの定義の並びが必要です", form);
                const inner = try r.localMacros(scope, args[0], head == y.macrolet, scope.lambda);
                const b: macros.Builder = .{ .r = r };
                r.at_toplevel = toplevel_form;
                return r.resolve(try b.listStar(&.{y.locally}, Runtime.consPtr(Runtime.consPtr(form).cdr).cdr), &inner);
            }
            if (head == y.progn or head == y.locally) {
                var decls: Decls = .{};
                const body = if (head == y.locally) try r.parseBody(args, false, &decls) else args;
                const inner: Scope = .{ .parent = scope, .lambda = scope.lambda, .vars = try r.scopeVars(&.{}, &decls, scope.lambda), .inline_decls = decls.inlines.items };
                for (decls.specials.items) |name| {
                    if (expansion_api.expansion(r.rt, scope, name, true) != Value.unbound)
                        return r.failForm("シンボルマクロを SPECIAL と宣言できません", name);
                }
                const env = if (head == y.locally) &inner else scope;
                if (body.len == 0) return r.node(.{ .constant = Value.nil });
                if (!toplevel_form) return r.resolveBody(body, env);
                const nodes = try r.arena.alloc(*Node, body.len);
                for (body, 0..) |f, i| {
                    r.at_toplevel = true;
                    nodes[i] = try r.resolve(f, env);
                    r.at_toplevel = false;
                }
                return if (nodes.len == 1) nodes[0] else r.node(.{ .progn = nodes });
            }
            if (head == y.let) return r.resolveLet(form, args, scope);
            if (head == y.@"let*") return r.resolveLetStar(form, args, scope);
            if (head == y.setq) return r.resolveSetq(form, args, scope);
            if (head == y.function) return r.resolveFunction(form, args, scope);
            if (head == y.lambda) return r.node(.{ .lambda = try r.resolveLambda(form, scope) });
            if (head == y.declare) return r.fail(.program_error, "DECLARE はこの位置には書けません", form);
            if (head == y.defun) return r.resolveDefun(form, args, scope);
            if (head == y.defvar) return r.resolveDefvar(form, args, scope, false, toplevel_form);
            if (head == y.defparameter) return r.resolveDefvar(form, args, scope, true, toplevel_form);
            if (head == y.progv) return r.resolveProgv(form, args, scope);
            if (head == y.defmacro or head == r.rt.sys_compiler_definition or head == r.rt.sys_define_type) return r.resolveDefmacro(form, args, scope, toplevel_form, head == r.rt.sys_define_type);
            if (head == y.@"eval-when") return r.resolveEvalWhen(form, args, scope, toplevel_form);
            if (head == y.@"multiple-value-bind") return r.resolveMvBind(form, args, scope);
            if (head == y.@"multiple-value-list") {
                if (args.len != 1) return r.failForm("MULTIPLE-VALUE-LIST の引数は1つです", form);
                return r.node(.{ .mv_list = try r.resolve(args[0], scope) });
            }
            if (head == y.@"multiple-value-prog1") {
                if (args.len < 1) return r.failForm("MULTIPLE-VALUE-PROG1 には引数が必要です", form);
                return r.node(.{ .mv_prog1 = .{ .first = try r.resolve(args[0], scope), .rest = try r.resolveArgs(args[1..], scope) } });
            }
            if (head == y.@"multiple-value-call") {
                if (args.len < 1) return r.failForm("MULTIPLE-VALUE-CALL には関数が必要です", form);
                return r.resolve(try macros.expandMvCall(r, args), scope);
            }
            if (head == y.@"destructuring-bind") return r.resolve(try macros.expandDestructuringBind(r, form, args), scope);
            if (head == r.rt.sys_quasiquote) {
                if (args.len != 1) return r.failForm("QUASIQUOTE の引数は1つです", form);
                return r.resolve(try macros.expandQuasiquote(r, args[0]), scope);
            }
            if (head == y.block) {
                if (args.len < 1) return r.failForm("BLOCK には名前が必要です", form);
                if (!isSymbol(args[0])) return r.failForm("BLOCK の名前はシンボルでなければなりません", args[0]);
                return r.resolveBlock(args[0], args[1..], scope);
            }
            if (head == y.@"return-from") return r.resolveReturnFrom(form, args, scope);
            if (head == y.tagbody) return r.resolveTagbody(args, scope);
            if (head == y.go) return r.resolveGo(form, args, scope);
            if (head == y.@"catch") {
                if (args.len < 1) return r.failForm("CATCH にはタグが必要です", form);
                const tag = try r.resolve(args[0], scope);
                const body = if (args.len == 1) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(args[1..], scope);
                return r.node(.{ .catch_ = .{ .tag = tag, .body = body } });
            }
            if (head == y.throw) {
                if (args.len != 2) return r.failForm("THROW の引数はタグと値の2つです", form);
                return r.node(.{ .throw_ = .{ .tag = try r.resolve(args[0], scope), .value = try r.resolve(args[1], scope) } });
            }
            if (head == y.@"unwind-protect") {
                if (args.len < 1) return r.failForm("UNWIND-PROTECT には保護するフォームが必要です", form);
                const inner: Scope = .{ .parent = scope, .lambda = scope.lambda, .vars = &.{}, .barrier = true };
                const protected = try r.resolve(args[0], &inner);
                const cleanup = try r.arena.alloc(*Node, args.len - 1);
                for (args[1..], 0..) |f, i| cleanup[i] = try r.resolve(f, &inner);
                return r.node(.{ .unwind_protect = .{ .protected = protected, .cleanup = cleanup } });
            }
            if (head == y.flet) return r.resolveLocalFunctions(form, args, scope, false);
            if (head == y.labels) return r.resolveLocalFunctions(form, args, scope, true);
            // 局所関数の呼び出し（大域の関数・マクロより優先：CLHS 3.1.2.1.2.3）
            if (lookupFn(scope, head)) |v| {
                try r.reference(v, scope.lambda);
                return r.node(.{ .call = .{
                    .callee = try r.node(.{ .lex_ref = v }),
                    .args = try r.resolveArgs(args, scope),
                } });
            }

            const s = r.rt.symbolPtr(head);
            if (s.hasFlag(SymbolFlags.special_operator))
                return r.fail(.unimplemented, "この特殊演算子は未実装です", head);
            const local = scope.binding(head, false);
            if (local != null or s.hasFlag(SymbolFlags.macro)) {
                if ((local orelse s.function) == Value.unbound) return r.fail(.unimplemented, "このマクロは未実装です", head);
                // マクロを展開して、その結果を解決する。トップレベルのフォームの展開結果もトップレベル（CLHS 3.2.3.1）
                const expansion = try r.macroexpand(form, local orelse s.function, scope);
                // VM はトップレベルの PROGN 全体を実行前に解決する。後続の束縛と
                // 呼び出しに効く印だけを先に付ける。compile-file では EVAL-WHEN が実行する。
                if (head == y.declaim and toplevel_form and !r.compile_file)
                    r.noteProclamations(args);
                r.at_toplevel = toplevel_form;
                defer r.at_toplevel = false;
                return r.resolve(expansion, scope);
            }
            if (r.compile_file or r.in_function or r.compiled_context) {
                if (try r.compilerExpansion(form, head, args, scope)) |expanded| {
                    r.at_toplevel = toplevel_form;
                    return r.resolve(expanded, scope);
                }
            }
            return r.resolveCall(head, args, scope);
        }
        if (head.isCons() and Runtime.consPtr(head).car == y.lambda) {
            const l = try r.resolveLambda(head, scope);
            return r.node(.{ .call = .{
                .callee = try r.node(.{ .lambda = l }),
                .args = try r.resolveArgs(args, scope),
            } });
        }
        return r.fail(.program_error, "関数の位置に書けないものです", head);
    }

    fn noteProclamations(r: *Resolver, specs: []const Value) void {
        const y = r.rt.syms;
        for (specs) |spec| {
            if (!spec.isCons()) continue;
            const id = Runtime.consPtr(spec).car;
            if (id != y.special and id != y.@"inline" and id != y.notinline) continue;
            var names = Runtime.consPtr(spec).cdr;
            while (names.isCons()) : (names = Runtime.consPtr(names).cdr) {
                const name = Runtime.consPtr(names).car;
                if (!isSymbol(name)) continue;
                const s = r.rt.symbolPtr(name);
                if (id == y.special) {
                    if (name != Value.nil and s.package != r.rt.cl.obj and !s.hasFlag(SymbolFlags.constant | SymbolFlags.keyword | SymbolFlags.global_symbol_macro))
                        s.header.flags |= SymbolFlags.special;
                } else if (id == y.notinline) {
                    s.header.flags |= SymbolFlags.notinline;
                } else s.header.flags &= ~SymbolFlags.notinline;
            }
        }
    }

    fn resolveArgs(r: *Resolver, args: []const Value, scope: *const Scope) Error![]*Node {
        if (args.len >= thread_mod.call_arguments_limit)
            return r.fail(.program_error, "引数が多すぎます（call-arguments-limit を超えています）", Value.fromFixnum(@intCast(args.len)));
        const nodes = try r.arena.alloc(*Node, args.len);
        for (args, 0..) |a, i| nodes[i] = try r.resolve(a, scope);
        return nodes;
    }

    /// CL の関数を高速経路にできるか（CL パッケージの関数の再定義は未定義の動作：CLHS 11.1.2.1.2）
    fn primFor(r: *Resolver, sym: Value, nargs: usize, scope: *const Scope) ?ir.Prim {
        const y = r.rt.syms;
        if (scope.isNotinline(r.rt, sym)) return null;
        if (nargs == 1) {
            if (sym == y.car) return .car;
            if (sym == y.cdr) return .cdr;
            if (sym == y.not or sym == y.null) return .not;
            if (sym == y.@"1+") return .add1;
            if (sym == y.@"1-") return .sub1;
        } else if (nargs == 2) {
            if (sym == y.cons) return .cons;
            if (sym == y.eq) return .eq;
            if (sym == y.@"+") return .add2;
            if (sym == y.@"-") return .sub2;
            if (sym == y.@"<") return .lt2;
            if (sym == y.@">") return .gt2;
            if (sym == y.@"<=") return .le2;
            if (sym == y.@">=") return .ge2;
            if (sym == y.@"=") return .numeq2;
        }
        return null;
    }

    fn compilerExpansion(r: *Resolver, form: Value, head: Value, args: []Value, scope: *const Scope) Error!?Value {
        const y = r.rt.syms;
        var name = head;
        if (head == y.funcall and args.len > 0 and args[0].isCons()) {
            const arg = Runtime.consPtr(args[0]);
            if ((arg.car == y.function or arg.car == y.quote) and arg.cdr.isCons()) {
                const tail = Runtime.consPtr(arg.cdr);
                if (tail.cdr != Value.nil) return null;
                name = tail.car;
                if (arg.car == y.function and scope.binding(name, false) != null) return null;
            }
        }
        const setf = r.setfName(name);
        const sym = setf orelse name;
        if (!isSymbol(sym) or sym == Value.nil or scope.notinlineName(r.rt, sym, setf != null)) return null;
        const f = expansion_api.property(r.rt, sym, if (setf != null) "%SETF-COMPILER-MACRO" else "%COMPILER-MACRO");
        if (f == Value.unbound or f == Value.nil) return null;
        const expanded = try r.macroexpand(form, f, scope);
        return if (expanded == form) null else expanded;
    }

    fn resolveCall(r: *Resolver, sym: Value, args: []const Value, scope: *const Scope) Error!*Node {
        const nodes = try r.resolveArgs(args, scope);
        if (r.primFor(sym, args.len, scope)) |op| return r.node(.{ .prim = .{ .op = op, .args = nodes } });
        // (values a ...)：多値を作る（CL パッケージの関数なので、直接の命令にしてよい）
        if (sym == r.rt.syms.values and !scope.isNotinline(r.rt, sym)) {
            if (nodes.len >= thread_mod.mv_limit) return r.failForm("値が多すぎます（multiple-values-limit を超えています）", Value.fromFixnum(@intCast(nodes.len)));
            return r.node(.{ .values = nodes });
        }
        // (funcall f a ...) は、関数の値を直接呼ぶ命令にする
        if (sym == r.rt.syms.funcall and nodes.len >= 1 and !scope.isNotinline(r.rt, sym)) {
            return r.node(.{ .call = .{ .callee = nodes[0], .args = nodes[1..] } });
        }
        return r.node(.{ .call_global = .{ .sym = sym, .args = nodes } });
    }

    fn resolveFunction(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len != 1) return r.fail(.program_error, "FUNCTION の引数は1つです", form);
        const name = args[0];
        if (isSymbol(name)) {
            if (name == Value.nil) return r.fail(.program_error, "NIL は関数の名前にできません", form);
            if (lookupFn(scope, name)) |v| {
                try r.reference(v, scope.lambda);
                return r.node(.{ .lex_ref = v });
            }
            if (scope.binding(name, false) != null) return r.failForm("局所マクロは関数として参照できません", name);
            return r.node(.{ .global_fn = name });
        }
        if (name.isCons() and Runtime.consPtr(name).car == r.rt.syms.lambda)
            return r.node(.{ .lambda = try r.resolveLambda(name, scope) });
        if (r.setfName(name)) |sym| return r.node(.{ .global_setf_fn = sym });
        return r.failForm("関数の名前ではありません", name);
    }

    fn lambdaDoc(r: *Resolver, parts: []Value) Value {
        for (parts[1..], 1..) |f, i| {
            if (i + 1 == parts.len) break;
            if (f.isOther() and Runtime.kindOf(f) == .string) {
                return f;
            }
            if (!f.isCons() or Runtime.consPtr(f).car != r.rt.syms.declare) break;
        }
        return Value.nil;
    }

    fn resolveLambda(r: *Resolver, form: Value, scope: *const Scope) Error!*Lambda {
        const parts = try r.listItems(Runtime.consPtr(form).cdr, "LAMBDA の形が正しくありません");
        if (parts.len < 1) return r.fail(.program_error, "LAMBDA にはラムダリストが必要です", form);
        return r.resolveLambdaParts(parts, Value.nil, .none, scope, null);
    }

    /// (block 名前 本体...)。本体を、名前の見える範囲で解決する
    fn resolveBlock(r: *Resolver, name: Value, forms: []const Value, scope: *const Scope) Error!*Node {
        const l = scope.lambda;
        const token = try r.arena.create(Var);
        token.* = .{ .name = Value.unbound, .owner = l, .slot = ir.no_slot };
        const blk = try r.arena.create(ir.Block);
        blk.* = .{ .name = name, .lambda = l, .token = token };
        try l.blocks.append(r.arena, blk);
        const bindings = try r.arena.alloc(BlockBinding, 1);
        bindings[0] = .{ .name = name, .blk = blk };
        const inner: Scope = .{ .parent = scope, .lambda = l, .vars = &.{}, .blocks = bindings };
        const body = if (forms.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(forms, &inner);
        return r.node(.{ .block = .{ .blk = blk, .body = body } });
    }

    /// (tagbody {タグ | フォーム}...)（Phase 19）。タグはシンボルか整数（bignum を含む）、フォームは複合フォーム（CLHS tagbody）。
    /// タグは eql で比べる。それ以外のアトムと、同じタグの重複は program-error（SBCL 2.6.7 と同じ）
    fn resolveTagbody(r: *Resolver, args: []Value, scope: *const Scope) Error!*Node {
        const l = scope.lambda;
        const token = try r.arena.create(Var);
        token.* = .{ .name = Value.unbound, .owner = l, .slot = ir.no_slot };
        const tb = try r.arena.create(ir.Tagbody);
        tb.* = .{ .lambda = l, .token = token };
        try l.tagbodies.append(r.arena, tb);
        var bindings: std.ArrayList(TagBinding) = .empty;
        for (args) |a| {
            if (a.isCons()) continue;
            const integer = a.isFixnum() or (a.isOther() and Runtime.kindOf(a) == .bignum);
            if (!(isSymbol(a) or integer)) return r.failForm("TAGBODY のタグはシンボルか整数でなければなりません", a);
            for (bindings.items) |b| if (eql2(b.name, a)) return r.failForm("TAGBODY に同じタグが2回あります", a);
            try bindings.append(r.arena, .{ .name = a, .tb = tb, .index = @intCast(bindings.items.len) });
        }
        tb.ntags = @intCast(bindings.items.len);
        const inner: Scope = .{ .parent = scope, .lambda = l, .vars = &.{}, .tags = bindings.items };
        const items = try r.arena.alloc(ir.TagItem, args.len);
        var tag: u32 = 0;
        for (args, 0..) |a, i| {
            if (a.isCons()) {
                items[i] = .{ .form = try r.resolve(a, &inner) };
            } else {
                items[i] = .{ .tag = tag };
                tag += 1;
            }
        }
        return r.node(.{ .tagbody = .{ .tb = tb, .items = items } });
    }

    /// (go タグ)。同じ lambda の中で unwind-protect を横切らなければジャンプ、そうでなければ実行時の脱出
    fn resolveGo(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len != 1) return r.failForm("GO の引数はタグ1つです", form);
        const name = args[0];
        var crosses_barrier = false;
        var found: ?TagBinding = null;
        var s: ?*const Scope = scope;
        search: while (s) |sc| : (s = sc.parent) {
            for (sc.tags) |t| {
                if (eql2(t.name, name)) {
                    found = t;
                    break :search;
                }
            }
            if (sc.barrier) crosses_barrier = true;
        }
        const t = found orelse return r.failForm("GO のタグが見えません", name);
        const nonlocal = crosses_barrier or t.tb.lambda != scope.lambda;
        if (nonlocal) {
            try r.mark(&t.tb.needs_entry);
            try r.reference(t.tb.token, scope.lambda);
        }
        return r.node(.{ .go_ = .{ .tb = t.tb, .index = t.index, .nonlocal = nonlocal } });
    }

    /// (return-from 名前 [値])。同じ lambda の中で unwind-protect を横切らなければジャンプ、そうでなければ実行時の脱出
    fn resolveReturnFrom(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 1 or args.len > 2) return r.failForm("RETURN-FROM の引数は名前と値です", form);
        const name = args[0];
        if (!isSymbol(name)) return r.failForm("RETURN-FROM の名前はシンボルでなければなりません", name);
        var crosses_barrier = false;
        var found: ?*ir.Block = null;
        var s: ?*const Scope = scope;
        search: while (s) |sc| : (s = sc.parent) {
            var i = sc.blocks.len;
            while (i > 0) : (i -= 1) {
                if (sc.blocks[i - 1].name == name) {
                    found = sc.blocks[i - 1].blk;
                    break :search;
                }
            }
            if (sc.barrier) crosses_barrier = true;
        }
        const blk = found orelse return r.failForm("RETURN-FROM の名前の BLOCK が見えません", name);
        const value = if (args.len == 2) try r.resolve(args[1], scope) else try r.node(.{ .constant = Value.nil });
        const nonlocal = crosses_barrier or blk.lambda != scope.lambda;
        if (nonlocal) {
            try r.mark(&blk.needs_entry);
            try r.reference(blk.token, scope.lambda);
        } else {
            try r.mark(&blk.has_local);
        }
        return r.node(.{ .return_from = .{ .blk = blk, .value = value, .nonlocal = nonlocal } });
    }

    /// parts = (ラムダリスト 本体...)。fn_name は defun などで付ける関数の名前（無名なら NIL）。
    /// block_name があれば、本体を (block block_name ...) で囲む（defun・flet・labels・defmacro：CLHS 3.1.2.1.2.4 ほか）
    fn resolveLambdaParts(r: *Resolver, parts: []Value, fn_name: Value, fn_kind: Lambda.FnKind, scope: *const Scope, block_name: ?Value) Error!*Lambda {
        const all_params = try r.listItems(parts[0], "ラムダリストがドット対で終わっています");
        // &optional・&rest・&key・&aux があれば（Phase 17）、必須の引数の後ろを、名前のない引数（リスト）で受け取り、
        // 本体を (let* (分解の束縛...) 本体...) で囲む（分解束縛は defmacro・destructuring-bind と同じ：CLHS 3.4.1）。
        // 省略可能な引数を省いた呼び出しでは、リストは NIL なので確保しない
        var split: usize = all_params.len;
        for (all_params, 0..) |p, i| {
            if (r.isLambdaListKeyword(p)) {
                split = i;
                break;
            }
        }
        var params = all_params;
        var body_parts = parts;
        var rest_sym = Value.nil;
        if (split < all_params.len) {
            const b: macros.Builder = .{ .r = r };
            const tail = try b.list(all_params[split..]);
            rest_sym = try b.gensym("ARGS");
            var user_body = parts[1..];
            // 説明文字列は外す。宣言は、分解の let* の本体と、lambda の本体の両方に置く（必須の引数への宣言のため）
            if (user_body.len > 1 and user_body[0].isOther() and Runtime.kindOf(user_body[0]) == .string) user_body = user_body[1..];
            var decl_count: usize = 0;
            while (decl_count < user_body.len and user_body[decl_count].isCons() and Runtime.consPtr(user_body[decl_count]).car == r.rt.syms.declare) decl_count += 1;
            // 暗黙の block は本体だけを囲む（分解の束縛の初期値の式は、block の外：CLHS flet・defun）
            const inner_body = if (block_name) |bn| try macros.wrapBodyInBlock(r, bn, user_body) else user_body;
            const let_form = try macros.lambdaListTail(r, tail, rest_sym, inner_body);
            var new_parts: std.ArrayList(Value) = .empty;
            try new_parts.append(r.arena, parts[0]);
            try new_parts.appendSlice(r.arena, user_body[0..decl_count]);
            try new_parts.append(r.arena, let_form);
            body_parts = new_parts.items;
            var req: std.ArrayList(Value) = .empty;
            try req.appendSlice(r.arena, all_params[0..split]);
            try req.append(r.arena, rest_sym);
            params = req.items;
        }
        // 必須の引数だけなら、resolveLambdaRequired が本体（宣言の後ろ）を block で囲む
        const result = try r.resolveLambdaRequired(params, body_parts, fn_name, fn_kind, scope, if (rest_sym == Value.nil) block_name else null);
        result.documentation = r.lambdaDoc(parts);
        result.rest_param = rest_sym != Value.nil;
        return result;
    }

    fn resolveLambdaRequired(r: *Resolver, params: []Value, parts: []Value, fn_name: Value, fn_kind: Lambda.FnKind, scope: *const Scope, block_name: ?Value) Error!*Lambda {
        const l = try r.arena.create(Lambda);
        l.* = .{ .parent = scope.lambda, .name = parts[0], .fn_name = fn_name, .fn_kind = fn_kind };
        var decls: Decls = .{};
        const body = try r.parseBody(parts[1..], true, &decls);
        // 引数の変数。特殊変数の引数は、名前の見えない局所変数で受け取り、本体を (let ((*x* 引数)) ...) で囲む
        const params_vars = try r.arena.alloc(*Var, params.len);
        const scope_vars = try r.arena.alloc(*Var, params.len);
        var specials: std.ArrayList(*Var) = .empty;
        var special_inits: std.ArrayList(*Node) = .empty;
        for (params, 0..) |p, i| {
            if (r.isLambdaListKeyword(p)) return r.failForm("ラムダリストのキーワードの位置が正しくありません", p);
            try r.checkBindable(p);
            for (params[0..i]) |q| {
                if (q == p) return r.fail(.program_error, "ラムダリストに同じ変数が2回あります", p);
            }
            const v = try r.arena.create(Var);
            if (r.bindsSpecially(p, &decls)) {
                v.* = .{ .name = Value.unbound, .owner = l, .slot = l.newSlot() };
                const sv = try r.specialVar(p, l);
                scope_vars[i] = sv;
                try specials.append(r.arena, sv);
                try special_inits.append(r.arena, try r.node(.{ .lex_ref = v }));
            } else {
                v.* = .{ .name = p, .owner = l, .slot = l.newSlot() };
                scope_vars[i] = v;
            }
            params_vars[i] = v;
        }
        l.params = params_vars;
        const depth_slot = if (specials.items.len > 0) l.newSlot() else ir.no_slot;
        const inner: Scope = .{ .parent = scope, .lambda = l, .vars = try r.scopeVars(scope_vars, &decls, l), .inline_decls = decls.inlines.items };
        var body_node = if (block_name) |bn|
            try r.resolveBlock(bn, body, &inner)
        else if (body.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(body, &inner);
        if (specials.items.len > 0) {
            body_node = try r.node(.{ .let_ = .{ .vars = specials.items, .inits = special_inits.items, .body = body_node, .depth_slot = depth_slot } });
        }
        l.body = body_node;
        assignBlockTokens(l);
        return l;
    }

    /// defvar・defparameter（Zig で書いたブートストラップ用のマクロ：§11.1 の 6。Phase 14）。
    /// 名前を特殊変数と宣言する。
    ///   - トップレベルのフォームなら、コンパイルの時点でも宣言する（同じフォームの後ろの部分や、後のフォームの
    ///     コンパイルで、束縛が動的束縛になるように：CLHS 3.2.3.1、defvar「the compiler must recognize that the name
    ///     has been proclaimed special」）
    ///   - どちらの場合も、実行した時点で宣言する（トップレベルでない defvar は、実行されるまで宣言しない）
    ///   (defparameter 名前 初期値 [説明])  → (progn (zl-sys::%proclaim-special '名前) (setq 名前 初期値) '名前)
    ///   (defvar 名前 [初期値 [説明]])      → (progn (zl-sys::%proclaim-special '名前) (if (boundp '名前) nil (setq 名前 初期値)) '名前)
    fn resolveDefvar(r: *Resolver, form: Value, args: []Value, scope: *const Scope, parameter: bool, toplevel_form: bool) Error!*Node {
        const min: usize = if (parameter) 2 else 1;
        if (args.len < min or args.len > 3) return r.fail(.program_error, "DEFVAR・DEFPARAMETER の引数の数が正しくありません", form);
        const name = args[0];
        try r.checkBindable(name);
        if (toplevel_form and !r.rt.symbolPtr(name).hasFlag(SymbolFlags.global_symbol_macro))
            r.rt.symbolPtr(name).header.flags |= SymbolFlags.special;
        const name_node = try r.node(.{ .constant = name });
        const proclaim_args = try r.arena.alloc(*Node, 1);
        proclaim_args[0] = name_node;
        const proclaim = try r.node(.{ .call_global = .{ .sym = r.rt.sys_proclaim_special, .args = proclaim_args } });
        var forms: std.ArrayList(*Node) = .empty;
        try forms.append(r.arena, proclaim);
        if (args.len >= 2) {
            // 初期値は、宣言の後で解決する（初期値の中から名前を参照すると、特殊変数の参照になる）
            const set = try r.node(.{ .global_set = .{ .sym = name, .value = try r.resolve(args[1], scope) } });
            if (parameter) {
                try forms.append(r.arena, set);
            } else {
                const call_args = try r.arena.alloc(*Node, 1);
                call_args[0] = name_node;
                try forms.append(r.arena, try r.node(.{ .if_ = .{
                    .cond = try r.node(.{ .call_global = .{ .sym = r.rt.syms.boundp, .args = call_args } }),
                    .then = try r.node(.{ .constant = Value.nil }),
                    .else_ = set,
                } }));
            }
        }
        if (args.len == 3) {
            const docs = try r.arena.alloc(*Node, 2);
            docs[0] = name_node;
            docs[1] = try r.node(.{ .constant = args[2] });
            try forms.append(r.arena, try r.node(.{ .call_global = .{ .sym = try r.rt.intern(r.rt.sys, "%VARIABLE-DOC"), .args = docs } }));
        }
        try forms.append(r.arena, name_node);
        return r.node(.{ .progn = forms.items });
    }

    /// progv（特殊演算子。Phase 14）：(progv シンボルのリスト 値のリスト 本体...)
    fn resolveProgv(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 2) return r.fail(.program_error, "PROGV にはシンボルのリストと値のリストが必要です", form);
        const l = scope.lambda;
        const saved = l.next_slot;
        // 深さはシンボル・値の式より前に保存するので、番号もその式（の中の let）より前に割り当てる
        const depth_slot = l.newSlot();
        const syms = try r.resolve(args[0], scope);
        const vals = try r.resolve(args[1], scope);
        const body = if (args.len == 2) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(args[2..], scope);
        l.next_slot = saved;
        return r.node(.{ .progv = .{ .syms = syms, .vals = vals, .body = body, .depth_slot = depth_slot } });
    }

    /// defun（Zig で書いたブートストラップ用のマクロ：§11.1 の 6）。
    /// (defun 名前 ラムダリスト 本体...) を (zl-sys::%defun '名前 (lambda ラムダリスト 本体...)) にする。
    /// 関数の名前を付けた lambda にする（印字は #<FUNCTION 名前>）。
    /// 本体は (block 名前 ...) で囲む（(setf 名前) の関数なら block の名前は 名前）
    fn resolveDefun(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 2) return r.fail(.program_error, "DEFUN には名前とラムダリストが必要です", form);
        const name = args[0];
        if (name.isCons()) {
            // (defun (setf 名前) (新しい値 引数...) ...)：setf 関数（CLHS 5.1.2.9）
            const sym = r.setfName(name) orelse return r.failForm("関数の名前ではありません", name);
            const l = try r.resolveLambdaParts(args[1..], name, .global, scope, sym);
            const set_args = try r.arena.alloc(*Node, 2);
            set_args[0] = try r.node(.{ .constant = name });
            set_args[1] = try r.node(.{ .lambda = l });
            const forms = try r.arena.alloc(*Node, 2);
            forms[0] = try r.node(.{ .call_global = .{ .sym = r.rt.sys_set_fdefinition, .args = set_args } });
            forms[1] = try r.node(.{ .constant = name });
            return r.node(.{ .progn = forms });
        }
        if (!isSymbol(name) or name == Value.nil) return r.fail(.program_error, "関数の名前はシンボルでなければなりません", name);
        const l = try r.resolveLambdaParts(args[1..], name, .global, scope, name);
        const call_args = try r.arena.alloc(*Node, 2);
        call_args[0] = try r.node(.{ .constant = name });
        call_args[1] = try r.node(.{ .lambda = l });
        return r.node(.{ .call_global = .{ .sym = r.rt.sys_defun, .args = call_args } });
    }

    /// flet・labels（局所関数）。
    /// flet：関数の本体は外側の範囲で解決する（自分自身も、同じ flet の他の関数も見えない）。
    ///       IR は (let ((f1 (lambda ...)) ...) 本体) と同じ形。
    /// labels：関数の本体から、同じ labels のすべての関数が見える（再帰・相互再帰）。
    ///       IR は (let ((f1 nil) ...) (setq f1 (lambda ...)) ... 本体) と同じ形。互いに参照する関数の変数は、
    ///       捕捉され代入されるので value_cell に入る（closure を作った後で書き込むため）。
    /// 関数の本体は (block 名前 ...) で囲む
    fn resolveLocalFunctions(r: *Resolver, form: Value, args: []Value, scope: *const Scope, labels: bool) Error!*Node {
        if (args.len < 1) return r.fail(.program_error, "FLET・LABELS には関数の定義の並びが必要です", form);
        const defs = try r.listItems(args[0], "FLET・LABELS の定義の並びがドット対で終わっています");
        const l = scope.lambda;
        const saved = l.next_slot;
        const names = try r.arena.alloc(Value, defs.len);
        const bodies = try r.arena.alloc([]Value, defs.len);
        for (defs, 0..) |d, i| {
            if (!d.isCons()) return r.fail(.program_error, "局所関数の定義の形が正しくありません", d);
            const parts = try r.listItems(d, "局所関数の定義の形が正しくありません");
            if (parts.len < 2) return r.fail(.program_error, "局所関数の定義には名前とラムダリストが必要です", d);
            const name = parts[0];
            if (name.isCons()) return r.fail(.unimplemented, "(setf 名前) の局所関数は未実装です（Phase 16 で実装予定）", name);
            if (!isSymbol(name) or name == Value.nil) return r.fail(.program_error, "関数の名前はシンボルでなければなりません", name);
            const s = r.rt.symbolPtr(name);
            if (s.hasFlag(SymbolFlags.special_operator))
                return r.fail(.program_error, "特殊演算子の名前は局所関数の名前にできません", name);
            // CL パッケージのシンボルは局所関数の名前にできない（CLHS 11.1.2.1.2。SBCL 2.6.7 ではパッケージのロックのエラー）
            // CLOS の次メソッド関数は、DEFMETHOD が局所的に束縛する。
            if (s.package == r.rt.cl.obj and
                name != (r.rt.findSymbol(r.rt.cl, "CALL-NEXT-METHOD") orelse unreachable).symbol and
                name != (r.rt.findSymbol(r.rt.cl, "NEXT-METHOD-P") orelse unreachable).symbol)
                return r.fail(.program_error, "COMMON-LISP パッケージのシンボルは局所関数の名前にできません", name);
            names[i] = name;
            bodies[i] = parts[1..];
        }
        const kind: Lambda.FnKind = if (labels) .labels else .flet;
        const vars = try r.arena.alloc(*Var, defs.len);
        const fns = try r.arena.alloc(FnBinding, defs.len);
        const lambdas = try r.arena.alloc(*Lambda, defs.len);
        if (!labels) {
            // flet：関数を先に外側の範囲で解決する
            for (bodies, 0..) |b, i| lambdas[i] = try r.resolveLambdaParts(b, names[i], kind, scope, names[i]);
        }
        for (names, 0..) |name, i| {
            const v = try r.arena.create(Var);
            v.* = .{ .name = name, .owner = l, .slot = l.newSlot() };
            vars[i] = v;
            fns[i] = .{ .name = name, .v = v };
        }
        const fn_scope = try r.arena.create(Scope);
        fn_scope.* = .{ .parent = scope, .lambda = l, .vars = &.{}, .fns = fns };
        if (labels) {
            for (bodies, 0..) |b, i| lambdas[i] = try r.resolveLambdaParts(b, names[i], kind, fn_scope, names[i]);
        }
        var decls: Decls = .{};
        const body = try r.parseBody(args[1..], false, &decls);
        const inner: Scope = .{ .parent = fn_scope, .lambda = l, .vars = try r.scopeVars(&.{}, &decls, l), .inline_decls = decls.inlines.items };
        const body_node = if (body.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(body, &inner);
        l.next_slot = saved;

        const inits = try r.arena.alloc(*Node, defs.len);
        if (!labels) {
            for (lambdas, 0..) |lam, i| inits[i] = try r.node(.{ .lambda = lam });
            return r.node(.{ .let_ = .{ .vars = vars, .inits = inits, .body = body_node } });
        }
        const forms = try r.arena.alloc(*Node, defs.len + 1);
        for (lambdas, 0..) |lam, i| {
            inits[i] = try r.node(.{ .constant = Value.nil });
            vars[i].assigned = true;
            forms[i] = try r.node(.{ .lex_set = .{ .v = vars[i], .value = try r.node(.{ .lambda = lam }) } });
        }
        forms[defs.len] = body_node;
        return r.node(.{ .let_ = .{ .vars = vars, .inits = inits, .body = try r.node(.{ .progn = forms }) } });
    }

    fn bindCompilerHandlers(r: *Resolver) Error!void {
        // 展開の内側の handler を優先し、外側には未実装や警告などをそのまま伝える。
        const handlers = r.rt.symbolPtr(r.rt.sys_handler_clusters).value;
        if (r.in_function and handlers.isCons()) {
            const boundary = try r.rt.intern(r.rt.sys, "*COMPILER-HANDLERS*");
            if (r.th.bind(boundary, handlers) == Value.unwind) return error.LispError;
        }
    }

    // 展開関数を作るときに外側の実行時の変数や関数を捕捉しない。
    fn macroScope(r: *Resolver, parent: ?*const Scope) Error!?*const Scope {
        const sc = parent orelse return null;
        const outer = try r.macroScope(sc.parent);
        if (sc.symbols.len + sc.macros.len + sc.vars.len + sc.fns.len == 0) return outer;
        const copy = try r.arena.create(Scope);
        copy.* = .{ .lambda = sc.lambda, .parent = outer, .vars = sc.vars, .fns = sc.fns, .symbols = sc.symbols, .macros = sc.macros };
        return copy;
    }

    pub fn evalLocal(r: *Resolver, form: Value, parent: ?*const Scope) Error!Value {
        const head = Runtime.consPtr(form).car;
        const args = try r.listItems(Runtime.consPtr(form).cdr, "局所定義の本体が不正です");
        var lambda: Lambda = .{ .parent = null };
        const locally = head == r.rt.syms.locally;
        if (!locally and args.len == 0) return r.failForm("局所マクロの定義の並びが必要です", form);
        var sc: Scope = if (locally) .{ .parent = parent, .vars = &.{}, .lambda = &lambda } else try r.localMacros(parent, args[0], head == r.rt.syms.macrolet, &lambda);
        var decls: Decls = .{};
        const body = try r.parseBody(if (locally) args else args[1..], false, &decls);
        for (decls.specials.items) |name| {
            if (expansion_api.expansion(r.rt, &sc, name, true) != Value.unbound)
                return r.failForm("シンボルマクロを SPECIAL と宣言できません", name);
        }
        sc.vars = try r.scopeVars(&.{}, &decls, &lambda);
        sc.inline_decls = decls.inlines.items;
        r.th.mv_count = 1;
        var result = Value.nil;
        for (body) |f| {
            result = @import("eval.zig").evalIn(r.th, f, &sc);
            if (result == Value.unwind) return error.LispError;
        }
        return result;
    }

    pub fn localMacros(r: *Resolver, parent: ?*const Scope, definitions: Value, functions: bool, lambda: *Lambda) Error!Scope {
        const defs = try r.listItems(definitions, "局所マクロの定義の並びが不正です");
        const bindings = try r.arena.alloc(MacroBinding, defs.len);
        const outer = if (functions) try r.macroScope(parent) else null;
        for (defs, bindings) |def, *binding| {
            const parts = try r.listItems(def, "局所マクロの定義が不正です");
            if (parts.len < 2 or (!functions and parts.len != 2)) return r.failForm("局所マクロの定義が不正です", def);
            const name = parts[0];
            if (!isSymbol(name) or name == Value.nil) return r.failForm("局所マクロの名前が不正です", name);
            const sym = r.rt.symbolPtr(name);
            if (functions) {
                if (sym.package == r.rt.cl.obj) return r.failForm("COMMON-LISP の名前は局所マクロにできません", name);
                const lam = try macros.macroLambda(r, parts[1], parts[2..], name, false, false);
                const f = @import("eval.zig").evalIn(r.th, lam, outer);
                if (f == Value.unwind) return error.LispError;
                try r.pins.pin(f);
                binding.* = .{ .name = name, .expansion = f };
            } else {
                try r.checkBindable(name);
                if (sym.hasFlag(SymbolFlags.special))
                    return r.failForm("特殊変数はシンボルマクロにできません", name);
                binding.* = .{ .name = name, .expansion = parts[1] };
            }
        }
        var inner: Scope = .{ .parent = parent, .lambda = lambda, .vars = &.{} };
        if (functions) inner.macros = bindings else inner.symbols = bindings;
        return inner;
    }

    fn macroexpand(r: *Resolver, form: Value, macro_fn: Value, scope: *const Scope) Error!Value {
        const depth = r.th.binding_depth;
        try r.bindCompilerHandlers();
        defer r.th.unbindTo(depth);
        const expansion = expansion_api.invoke(r.th, scope, macro_fn, form, !form.isCons());
        if (expansion == Value.unwind) return error.LispError;
        try r.pins.pin(expansion);
        return expansion;
    }

    /// defmacro（Zig で書いたブートストラップ用のマクロ：§11.1 の 6。Phase 15）。
    /// (defmacro 名前 ラムダリスト 本体...) → (zl-sys::%defmacro '名前 (lambda (#:whole #:env) (let* (分解の束縛...) 本体...)))
    /// トップレベルのフォームなら、コンパイルの時点でもマクロを定義する（同じフォームの後ろの部分や後のフォームで使えるように。
    /// CLHS 3.2.3.1、defmacro「the compiler must store the macro definition at compile time」）
    fn resolveDefmacro(r: *Resolver, form: Value, args: []Value, scope: *const Scope, toplevel_form: bool, is_type: bool) Error!*Node {
        if (args.len < 2) return r.failForm("DEFMACRO には名前とラムダリストが必要です", form);
        const name = args[0];
        const compiler = Runtime.consPtr(form).car == r.rt.sys_compiler_definition;
        const block = if (compiler) r.setfName(name) orelse name else name;
        if (!isSymbol(block) or block == Value.nil) return r.failForm("マクロの名前はシンボルでなければなりません", name);
        const setter = if (compiler) try r.rt.intern(r.rt.sys, "%DEFINE-COMPILER-MACRO") else if (is_type) r.rt.sys_deftype else r.rt.sys_defmacro;
        const lam_form = try macros.macroLambda(r, args[1], args[2..], block, is_type, compiler);
        // eval はトップレベルを一つずつ実行する。二重に解決すると
        // load-time-value の副作用も二度起きる。
        if (toplevel_form and r.compile_file) {
            const b: macros.Builder = .{ .r = r };
            const doc = r.lambdaDoc(args[1..]);
            const tail = Runtime.consPtr(Runtime.consPtr(lam_form).cdr);
            const info = if (doc == Value.nil) lam_form else try b.list(&.{ r.rt.syms.lambda, tail.car, doc, Runtime.consPtr(tail.cdr).car });
            const def_form = try b.list(&.{ setter, try b.quote(name), info, try b.quote(args[1]) });
            const eval_mod = @import("eval.zig");
            if (eval_mod.evalIn(r.th, def_form, scope) == Value.unwind) return error.LispError;
        }
        // 実行時の定義（名前の付いた関数にする：印字は #<FUNCTION (:MACRO 名前) …>）
        const parts = try r.listItems(Runtime.consPtr(lam_form).cdr, "LAMBDA の形が正しくありません");
        // 暗黙の block は macroLambda が本体に付けた（コンパイル時の定義と同じ形）
        const l = try r.resolveLambdaParts(parts, block, .macro, scope, null);
        l.name = args[1];
        l.documentation = r.lambdaDoc(args[1..]);
        // 3つ目の引数はラムダリスト（pretty printer が &body の位置を使う。Phase 24）
        const call_args = try r.arena.alloc(*Node, 3);
        call_args[0] = try r.node(.{ .constant = name });
        call_args[1] = try r.node(.{ .lambda = l });
        call_args[2] = try r.node(.{ .constant = args[1] });
        return r.node(.{ .call_global = .{ .sym = setter, .args = call_args } });
    }

    /// (setf シンボル) の形ならシンボルを返す
    fn setfName(r: *Resolver, name: Value) ?Value {
        if (!name.isCons()) return null;
        const c = Runtime.consPtr(name);
        if (c.car != r.rt.syms.setf or !c.cdr.isCons()) return null;
        const d = Runtime.consPtr(c.cdr);
        if (d.cdr != Value.nil or !isSymbol(d.car) or d.car == Value.nil) return null;
        return d.car;
    }

    /// eval-when（特殊演算子。CLHS 3.2.3.1。Phase 16）
    ///   eval の意味（VM）：:execute（execute・eval）があれば本体を progn として扱う。なければ NIL
    ///   compile-file の意味（ネイティブ）：トップレベルなら、:compile-toplevel で本体をその場で評価し、
    ///     :load-toplevel で本体をトップレベルの progn として扱う。トップレベルでなければ :execute だけを見る
    fn resolveEvalWhen(r: *Resolver, form: Value, args: []Value, scope: *const Scope, toplevel_form: bool) Error!*Node {
        if (args.len < 1) return r.failForm("EVAL-WHEN には状況の並びが必要です", form);
        const sits = try r.listItems(args[0], "EVAL-WHEN の状況の並びが正しくありません");
        var ct = false;
        var lt = false;
        var ex = false;
        const rt = r.rt;
        for (sits) |s| {
            if (s == try rt.internKeyword("COMPILE-TOPLEVEL") or s == rt.syms.compile) ct = true else if (s == try rt.internKeyword("LOAD-TOPLEVEL") or s == rt.syms.load) lt = true else if (s == try rt.internKeyword("EXECUTE") or s == rt.syms.eval) ex = true else return r.failForm("EVAL-WHEN の状況が正しくありません", s);
        }
        const body = args[1..];
        var use_body = ex;
        if (r.compile_file and toplevel_form) {
            if (ct) {
                const eval_mod = @import("eval.zig");
                for (body) |f| if (eval_mod.evalIn(r.th, f, scope) == Value.unwind) return error.LispError;
            }
            use_body = lt;
        }
        if (!use_body or body.len == 0) return r.node(.{ .constant = Value.nil });
        const nodes = try r.arena.alloc(*Node, body.len);
        for (body, 0..) |f, i| {
            r.at_toplevel = toplevel_form;
            nodes[i] = try r.resolve(f, scope);
            r.at_toplevel = false;
        }
        return if (nodes.len == 1) nodes[0] else r.node(.{ .progn = nodes });
    }

    /// multiple-value-bind（Phase 17）：(multiple-value-bind (変数...) フォーム 本体...)。
    /// フォームの値を順に変数に束縛する（足りない分は NIL、余った値は捨てる）。束縛は let と同じ（特殊変数・宣言）
    fn resolveMvBind(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 2) return r.failForm("MULTIPLE-VALUE-BIND には変数の並びとフォームが必要です", form);
        const names = try r.listItems(args[0], "MULTIPLE-VALUE-BIND の変数の並びが正しくありません");
        for (names, 0..) |n, i| {
            try r.checkBindable(n);
            for (names[0..i]) |q| if (q == n) return r.failForm("MULTIPLE-VALUE-BIND に同じ変数が2回あります", n);
        }
        const value_form = try r.resolve(args[1], scope);
        const l = scope.lambda;
        const saved = l.next_slot;
        var decls: Decls = .{};
        const body = try r.parseBody(args[2..], false, &decls);
        const vars = try r.arena.alloc(*Var, names.len);
        for (names, 0..) |name, i| {
            if (r.bindsSpecially(name, &decls)) {
                vars[i] = try r.specialVar(name, l);
            } else {
                const v = try r.arena.create(Var);
                v.* = .{ .name = name, .owner = l, .slot = l.newSlot() };
                vars[i] = v;
            }
        }
        const depth_slot = if (ir.hasSpecial(vars)) l.newSlot() else ir.no_slot;
        const inner: Scope = .{ .parent = scope, .lambda = l, .vars = try r.scopeVars(vars, &decls, l), .inline_decls = decls.inlines.items };
        const body_node = if (body.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(body, &inner);
        l.next_slot = saved;
        return r.node(.{ .mv_bind = .{ .vars = vars, .form = value_form, .body = body_node, .depth_slot = depth_slot } });
    }

    const Binding = struct { name: Value, init_form: Value };

    /// 束縛の1つ（var、(var)、(var init)）を読む
    fn parseBinding(r: *Resolver, b: Value) Error!Binding {
        var name = b;
        var init_form = Value.nil;
        if (b.isCons()) {
            const parts = try r.listItems(b, "LET の束縛の形が正しくありません");
            if (parts.len > 2) return r.fail(.program_error, "LET の束縛の形が正しくありません", b);
            name = parts[0];
            if (parts.len == 2) init_form = parts[1];
        }
        try r.checkBindable(name);
        return .{ .name = name, .init_form = init_form };
    }

    fn resolveLet(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 1) return r.fail(.program_error, "LET には束縛の並びが必要です", form);
        const bindings = try r.listItems(args[0], "LET の束縛の並びがドット対で終わっています");
        const names = try r.arena.alloc(Value, bindings.len);
        const inits = try r.arena.alloc(*Node, bindings.len);
        for (bindings, 0..) |b, i| {
            const parsed = try r.parseBinding(b);
            const name = parsed.name;
            const init_form = parsed.init_form;
            for (names[0..i]) |q| {
                if (q == name) return r.fail(.program_error, "LET に同じ変数が2回あります", name);
            }
            names[i] = name;
            // 初期値は外側の範囲で評価する（並列の束縛）
            inits[i] = try r.resolve(init_form, scope);
        }
        const l = scope.lambda;
        const saved = l.next_slot;
        var decls: Decls = .{};
        const body = try r.parseBody(args[1..], false, &decls);
        const vars = try r.arena.alloc(*Var, bindings.len);
        for (names, 0..) |name, i| {
            if (r.bindsSpecially(name, &decls)) {
                vars[i] = try r.specialVar(name, l);
            } else {
                const v = try r.arena.create(Var);
                v.* = .{ .name = name, .owner = l, .slot = l.newSlot() };
                vars[i] = v;
            }
        }
        const depth_slot = if (ir.hasSpecial(vars)) l.newSlot() else ir.no_slot;
        const inner: Scope = .{ .parent = scope, .lambda = l, .vars = try r.scopeVars(vars, &decls, l), .inline_decls = decls.inlines.items };
        const body_node = if (body.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(body, &inner);
        l.next_slot = saved;
        return r.node(.{ .let_ = .{ .vars = vars, .inits = inits, .body = body_node, .depth_slot = depth_slot } });
    }

    /// let*：束縛を順に行う。各初期値は、それより前の変数が見える範囲で評価する。
    /// 同じ名前の変数を2回束縛してよい（後の束縛が前の束縛を隠す。SBCL 2.6.7 と同じ）。
    /// IR は、変数1つの let_ を入れ子にしたものにする
    fn resolveLetStar(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len < 1) return r.fail(.program_error, "LET* には束縛の並びが必要です", form);
        const bindings = try r.listItems(args[0], "LET* の束縛の並びがドット対で終わっています");
        const l = scope.lambda;
        const saved = l.next_slot;
        var decls: Decls = .{};
        const body = try r.parseBody(args[1..], false, &decls);
        const vars = try r.arena.alloc(*Var, bindings.len);
        const inits = try r.arena.alloc(*Node, bindings.len);
        const depth_slots = try r.arena.alloc(u32, bindings.len);
        var cur: *const Scope = scope;
        for (bindings, 0..) |b, i| {
            const parsed = try r.parseBinding(b);
            // 初期値は、前の変数の局所変数の番号を確保した後で解決する（初期値の中の let が前の変数の番号を使わないように）
            inits[i] = try r.resolve(parsed.init_form, cur);
            depth_slots[i] = ir.no_slot;
            if (r.bindsSpecially(parsed.name, &decls)) {
                vars[i] = try r.specialVar(parsed.name, l);
                depth_slots[i] = l.newSlot();
            } else {
                const v = try r.arena.create(Var);
                v.* = .{ .name = parsed.name, .owner = l, .slot = l.newSlot() };
                vars[i] = v;
            }
            // macroLambda binds the user's &environment variable to parameter 1.
            if (l.fn_kind == .macro and parsed.init_form == l.params[1].name)
                l.macro_env = vars[i];
            const sc = try r.arena.create(Scope);
            sc.* = .{ .parent = cur, .lambda = l, .vars = vars[i .. i + 1] };
            cur = sc;
        }
        const inner: Scope = .{ .parent = cur, .lambda = l, .vars = try r.scopeVars(&.{}, &decls, l), .inline_decls = decls.inlines.items };
        var result = if (body.len == 0) try r.node(.{ .constant = Value.nil }) else try r.resolveBody(body, &inner);
        l.next_slot = saved;
        var i = bindings.len;
        while (i > 0) : (i -= 1) {
            result = try r.node(.{ .let_ = .{ .vars = vars[i - 1 .. i], .inits = inits[i - 1 .. i], .body = result, .depth_slot = depth_slots[i - 1] } });
        }
        return result;
    }

    fn resolveSetq(r: *Resolver, form: Value, args: []Value, scope: *const Scope) Error!*Node {
        if (args.len % 2 != 0) return r.fail(.program_error, "SETQ の引数は変数と値の組です", form);
        if (args.len == 0) return r.node(.{ .constant = Value.nil });
        const sets = try r.arena.alloc(*Node, args.len / 2);
        var i: usize = 0;
        while (i < args.len) : (i += 2) {
            const name = args[i];
            if (!isSymbol(name)) return r.fail(.program_error, "SETQ の変数はシンボルでなければなりません", name);
            const s = r.rt.symbolPtr(name);
            if (name == Value.nil or s.hasFlag(SymbolFlags.constant) or s.hasFlag(SymbolFlags.keyword))
                return r.fail(.program_error, "定数には代入できません", name);
            const expansion = expansion_api.expansion(r.rt, scope, name, true);
            if (expansion != Value.unbound) {
                const b: macros.Builder = .{ .r = r };
                const place = try r.macroexpand(name, expansion, scope);
                sets[i / 2] = try r.resolve(try b.list(&.{ r.rt.syms.setf, place, args[i + 1] }), scope);
                continue;
            }
            const value = try r.resolve(args[i + 1], scope);
            if (!s.hasFlag(SymbolFlags.special)) {
                var ignored = Value.unbound;
                if (lookup(scope, name, &ignored)) |v| {
                    if (!v.special) {
                        try r.reference(v, scope.lambda);
                        try r.mark(&v.assigned);
                        sets[i / 2] = try r.node(.{ .lex_set = .{ .v = v, .value = value } });
                        continue;
                    }
                }
            }
            sets[i / 2] = try r.node(.{ .global_set = .{ .sym = name, .value = value } });
        }
        if (sets.len == 1) return sets[0];
        return r.node(.{ .progn = sets });
    }
};

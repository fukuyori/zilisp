//! eval：フォームをコンパイルしてから VM で実行する（詳細設計 §5.1：評価器は作らない。D-1）。

const std = @import("std");
const Value = @import("../values/value.zig").Value;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const function = @import("../runtime/function.zig");
const vm = @import("../vm/vm.zig");
const resolver_mod = @import("resolver.zig");
const codegen = @import("codegen.zig");
const verify_ir = @import("verify_ir.zig");
const builtin = @import("builtin");

/// フォームを評価し、主値を返す。エラーなら Value.unwind（理由は th.fault と th.err）。
/// トップレベルの progn・マクロの展開結果・eval-when（:execute）の中のフォームは、1つずつコンパイルして実行する
/// （CLHS 3.2.3.1 のトップレベルのフォームの処理の順序。SBCL 2.6.7 の eval と同じ）。
/// これにより、(progn (defsetf f g) (setf (f x) 1)) の2つ目のフォームは、1つ目を実行した後で展開される
pub fn eval(th: *Thread, form: Value) Value {
    return evalIn(th, form, null);
}

const Scope = resolver_mod.Scope;
const api = @import("../primitives/macros.zig");

pub fn evalIn(th: *Thread, form: Value, local: ?*const Scope) Value {
    const rt = th.rt;
    const root = rt.roots.register(form) catch return th.outOfMemory();
    defer _ = rt.roots.unregister(root);
    var f = form;
    while (true) {
        const symbol = !f.isCons();
        const head = if (symbol) f else Runtime.consPtr(f).car;
        if (symbol) {
            if (!f.isOther() or Runtime.kindOf(f) != .symbol) break;
            const value = api.expansion(rt, local, f, true);
            if (value == Value.unbound) break;
            f = api.invoke(th, local, value, f, true);
            if (f == Value.unwind) return f;
            _ = rt.roots.set(root, f);
            continue;
        }
        if (head == rt.syms.locally or head == rt.syms.macrolet or head == rt.syms.@"symbol-macrolet") {
            var pins = codegen.Pins.init(rt) catch return th.outOfMemory();
            defer pins.deinit();
            var arena: std.heap.ArenaAllocator = .init(rt.gpa);
            defer arena.deinit();
            var r = resolver_mod.Resolver.init(th, arena.allocator(), &pins);
            return r.evalLocal(f, local) catch |err| return switch (err) {
                error.LispError => Value.unwind,
                error.OutOfMemory => th.outOfMemory(),
            };
        }
        if (head == rt.syms.progn) {
            // 本体が空なら NIL 1 つ（前の多値を残さない。Codex のレビュー P25 14回目）
            th.mv_count = 1;
            var result = Value.nil;
            var x = Runtime.consPtr(f).cdr;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
                result = evalIn(th, Runtime.consPtr(x).car, local);
                if (result == Value.unwind) return result;
            }
            return result;
        }
        if (head == rt.syms.@"eval-when") {
            const rest = Runtime.consPtr(f).cdr;
            if (!rest.isCons()) break; // 形の誤りは Resolver が報告する
            th.mv_count = 1; // 実行しない、または本体が空なら NIL 1 つ
            if (!hasExecute(th, Runtime.consPtr(rest).car)) return Value.nil;
            var result = Value.nil;
            var x = Runtime.consPtr(rest).cdr;
            while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
                result = evalIn(th, Runtime.consPtr(x).car, local);
                if (result == Value.unwind) return result;
            }
            return result;
        }
        // マクロなら展開して、その結果をトップレベルのフォームとして続ける
        if (!(head == Value.nil or (head.isOther() and Runtime.kindOf(head) == .symbol))) break;
        const function_value = api.expansion(rt, local, head, false);
        if (function_value == Value.unbound) break;
        const expansion = api.invoke(th, local, function_value, f, false);
        if (expansion == Value.unwind) return expansion;
        _ = rt.roots.set(root, expansion);
        f = expansion;
    }
    const closure = compileIn(th, f, local);
    if (closure == Value.unwind) return closure;
    return vm.run(th, closure, &.{});
}

/// eval-when の状況の並びに :execute（execute・eval）があるか
fn hasExecute(th: *Thread, sits: Value) bool {
    const rt = th.rt;
    const kw = rt.internKeyword("EXECUTE") catch return false;
    var x = sits;
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
        const s = Runtime.consPtr(x).car;
        if (s == kw or s == rt.syms.eval) return true;
    }
    return false;
}

/// フォームを、引数のない closure にコンパイルする。エラーなら Value.unwind
pub fn compile(th: *Thread, form: Value) Value {
    return compileIn(th, form, null);
}

fn compileIn(th: *Thread, form: Value, local: ?*const Scope) Value {
    const rt = th.rt;
    // コンパイルの間、フォームを GC のルートにする（IR が持つ定数はフォームから届く：§5.4）
    const root = rt.roots.register(form) catch return th.outOfMemory();
    defer _ = rt.roots.unregister(root);
    var pins = codegen.Pins.init(rt) catch return th.outOfMemory();
    defer pins.deinit();
    var arena: std.heap.ArenaAllocator = .init(rt.gpa);
    defer arena.deinit();

    var r = resolver_mod.Resolver.init(th, arena.allocator(), &pins);
    r.outer_scope = local;
    const lambda = r.toplevel(form) catch |err| return switch (err) {
        error.LispError => Value.unwind,
        error.OutOfMemory => th.outOfMemory(),
    };
    if (builtin.mode == .debug or builtin.is_test) {
        verify_ir.verify(lambda) catch |err| std.debug.panic("Resolver が作った IR が正しくありません: {t}", .{err});
    }
    const code = codegen.compileLambda(rt, arena.allocator(), &pins, lambda) catch return th.outOfMemory();
    return function.makeClosure(rt, code, &vm.closureEntry, &.{}) catch th.outOfMemory();
}

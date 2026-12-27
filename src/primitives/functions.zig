//! funcall・apply、format（最小版）。印字の関数は streams.zig（Phase 23）。

const std = @import("std");
const Value = @import("../values/value.zig").Value;
const thread_mod = @import("../runtime/thread.zig");
const Thread = thread_mod.Thread;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const printer = @import("../printer/printer.zig");

pub fn funcall(th: *Thread, args: []const Value) Value {
    return th.call(args[0], args[1..]);
}

/// (apply f a1 ... an list)：引数を VM の値スタックの上に並べて呼ぶ（並べた値は GC のルートになる）
pub fn apply(th: *Thread, args: []const Value) Value {
    const f = args[0];
    const fixed = args[1 .. args.len - 1];
    const spread = args[args.len - 1];
    var n: usize = fixed.len;
    var x = spread;
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) n += 1;
    if (x != Value.nil) return th.typeError(spread, th.rt.syms.list);
    if (n >= thread_mod.call_arguments_limit)
        return th.signal(.program_error, "引数が多すぎます（call-arguments-limit を超えています）", Value.fromFixnum(@intCast(n)), Value.unbound);
    const slots = th.vm.reserve(n) orelse return th.stackExhausted("VM の値スタックが溢れました");
    defer th.vm.release(n);
    @memcpy(slots[0..fixed.len], fixed);
    var i = fixed.len;
    x = spread;
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {
        slots[i] = Runtime.consPtr(x).car;
        i += 1;
    }
    return th.call(f, slots);
}

fn writeFailed(th: *Thread) Value {
    return th.signal(.simple_error, "出力に失敗しました", Value.unbound, Value.unbound);
}

fn isString(v: Value) bool {
    return v.isOther() and Runtime.kindOf(v) == .string;
}

fn writeCp(w: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    var b: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &b) catch return w.writeByte('?');
    try w.writeAll(b[0..len]);
}

// ---------------------------------------------------------------------------
// 関数の定義と参照（Phase 10）

fn isSymbol(v: Value) bool {
    return v == Value.nil or (v.isOther() and Runtime.kindOf(v) == .symbol);
}

/// ZILISP-SYSTEM::%DEFUN 名前 関数：defun の展開先。関数をシンボルの関数セルに置き、名前を返す
pub fn sysDefun(th: *Thread, args: []const Value) Value {
    const name = args[0];
    const f = args[1];
    if (!isSymbol(name) or name == Value.nil) return th.typeError(name, th.rt.syms.symbol);
    const s = th.rt.symbolPtr(name);
    // CL パッケージのシンボルの関数は再定義できない（CLHS 11.1.2.1.2。SBCL 2.6.7 ではパッケージのロックのエラー）
    if (s.package == th.rt.cl.obj and !th.rt.booting)
        return th.signal(.package_error, "COMMON-LISP パッケージのシンボルの関数は定義できません", name, Value.unbound);
    s.function = f;
    return refreshTrace(th, name, name);
}

/// fboundp：関数・マクロ・特殊演算子の名前なら真（関数ならその関数を返す。SBCL 2.6.7 と同じ）
pub fn fboundp(th: *Thread, args: []const Value) Value {
    const name = args[0];
    // (setf 名前)：setf の関数があるか（CLHS fboundp は関数の名前を受け取る。Phase 26：構造体のアクセサの確認に使う）
    if (name.isCons()) {
        const c = Runtime.consPtr(name);
        const setf_sym = (th.rt.findSymbol(th.rt.cl, "SETF") orelse unreachable).symbol;
        if (c.car == setf_sym and c.cdr.isCons() and Runtime.consPtr(c.cdr).cdr == Value.nil) {
            const sym = Runtime.consPtr(c.cdr).car;
            if (isSymbol(sym) and sym != Value.nil) {
                const f = th.rt.symbolPtr(sym).setf_function;
                return if (f != Value.unbound) f else Value.nil;
            }
        }
    }
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    const s = th.rt.symbolPtr(name);
    if (s.function != Value.unbound) return s.function;
    const flags = @import("../values/object.zig").SymbolFlags;
    if (s.hasFlag(flags.special_operator) or s.hasFlag(flags.macro)) return th.rt.t;
    return Value.nil;
}

/// special-operator-p：特殊演算子の名前なら T（CLHS special-operator-p。Codex のレビュー P25 11回目：assert が使う）
pub fn specialOperatorP(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    const flags = @import("../values/object.zig").SymbolFlags;
    return if (th.rt.symbolPtr(name).hasFlag(flags.special_operator)) th.rt.t else Value.nil;
}

/// symbol-function：シンボルの関数セルの関数（なければ undefined-function）
pub fn symbolFunction(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    const f = th.rt.symbolPtr(name).function;
    if (f == Value.unbound) return th.signal(.undefined_function, "", name, Value.unbound);
    return definitionValue(th, name, f);
}

// ---------------------------------------------------------------------------
// 特殊変数の値（Phase 14。値は今の動的な値：§6.5 の shallow binding）

pub fn boundp(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    return th.rt.boolean(th.rt.symbolPtr(name).value != Value.unbound);
}

pub fn symbolValue(th: *Thread, args: []const Value) Value {
    if (th.debugger != null and isSymbol(args[0]) and th.rt.symbolPtr(args[0]).value == Value.unbound)
        return th.call(th.rt.findSymbol(th.rt.sys, "%REPL-UNBOUND").?.symbol, args);
    return rawSymbolValue(th, args);
}

/// 対話用の restart を束縛した後の読み直し。再帰的に同じ restart を作らない。
pub fn rawSymbolValue(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    const v = th.rt.symbolPtr(name).value;
    if (v == Value.unbound) return th.signal(.unbound_variable, "", name, Value.unbound);
    return v;
}

fn checkAssignable(th: *Thread, name: Value) ?Value {
    if (!isSymbol(name)) return th.typeError(name, th.rt.syms.symbol);
    const flags = @import("../values/object.zig").SymbolFlags;
    const s = th.rt.symbolPtr(name);
    if (name == Value.nil or s.hasFlag(flags.constant) or s.hasFlag(flags.keyword))
        return th.signal(.program_error, "定数には代入できません", name, Value.unbound);
    return null;
}

pub fn set(th: *Thread, args: []const Value) Value {
    if (checkAssignable(th, args[0])) |e| return e;
    th.rt.symbolPtr(args[0]).value = args[1];
    return args[1];
}

pub fn makunbound(th: *Thread, args: []const Value) Value {
    if (checkAssignable(th, args[0])) |e| return e;
    th.rt.symbolPtr(args[0]).value = Value.unbound;
    return args[0];
}

pub fn sysProclaimInline(th: *Thread, args: []const Value) Value {
    if (!isSymbol(args[0])) return th.typeError(args[0], th.rt.syms.symbol);
    const flag = @import("../values/object.zig").SymbolFlags.notinline;
    const sym = th.rt.symbolPtr(args[0]);
    if (args[1] == Value.nil) sym.header.flags &= ~flag else sym.header.flags |= flag;
    return Value.nil;
}

/// ZILISP-SYSTEM::%PROCLAIM-SPECIAL 名前：名前を特殊変数と宣言する（defvar・defparameter を実行した時点）
pub fn sysProclaimSpecial(th: *Thread, args: []const Value) Value {
    // PROCLAIM では定数のエラーの種類と CL のパッケージの保護を SBCL に合わせる。
    if (args.len == 2 and args[1] != Value.nil) {
        if (!isSymbol(args[0])) return th.typeError(args[0], th.rt.syms.symbol);
        const sym = th.rt.symbolPtr(args[0]);
        const flags = @import("../values/object.zig").SymbolFlags;
        if (sym.hasFlag(flags.constant | flags.keyword))
            return th.signal(.simple_error, "定数は特殊変数にできません", args[0], Value.unbound);
        if (sym.package == th.rt.cl.obj)
            return th.signal(.package_error, "COMMON-LISP の名前は特殊変数にできません", th.rt.cl.obj, Value.unbound);
    }
    if (checkAssignable(th, args[0])) |e| return e;
    if (th.rt.symbolPtr(args[0]).hasFlag(@import("../values/object.zig").SymbolFlags.global_symbol_macro))
        return th.signal(.simple_error, "シンボルマクロは特殊変数にできません", args[0], Value.unbound);
    th.rt.symbolPtr(args[0]).header.flags |= @import("../values/object.zig").SymbolFlags.special;
    return args[0];
}

// ---------------------------------------------------------------------------
// シンボルの属性リストと関数（Phase 16）

/// get シンボル 指示子 [既定値]
pub fn get(th: *Thread, args: []const Value) Value {
    if (!isSymbol(args[0])) return th.typeError(args[0], th.rt.syms.symbol);
    const lists = @import("lists.zig");
    var a = [_]Value{ th.rt.symbolPtr(args[0]).plist, args[1], if (args.len > 2) args[2] else Value.nil };
    return lists.getf(th, &a);
}

/// ZILISP-SYSTEM::%PUT シンボル 指示子 [既定値] 値：(setf (get ...) 値) の展開先。値を返す
pub fn sysPut(th: *Thread, args: []const Value) Value {
    if (!isSymbol(args[0])) return th.typeError(args[0], th.rt.syms.symbol);
    const lists = @import("lists.zig");
    const s = th.rt.symbolPtr(args[0]);
    const v = args[args.len - 1];
    var a = [_]Value{ s.plist, args[1], v };
    const p = lists.sysPutf(th, &a);
    if (p == Value.unwind) return p;
    th.rt.symbolPtr(args[0]).plist = p;
    return v;
}

pub fn symbolPlist(th: *Thread, args: []const Value) Value {
    if (!isSymbol(args[0])) return th.typeError(args[0], th.rt.syms.symbol);
    return th.rt.symbolPtr(args[0]).plist;
}

/// 関数の名前（シンボル、または (setf シンボル)）の、関数を置く欄
fn functionCell(th: *Thread, name: Value, writing: bool) ?*Value {
    if (isSymbol(name) and name != Value.nil) return &th.rt.symbolPtr(name).function;
    if (name.isCons()) {
        const c = @import("../runtime/runtime.zig").Runtime.consPtr(name);
        const setf_sym = (th.rt.findSymbol(th.rt.cl, "SETF") orelse unreachable).symbol;
        if (c.car == setf_sym and c.cdr.isCons()) {
            const sym = @import("../runtime/runtime.zig").Runtime.consPtr(c.cdr).car;
            if (isSymbol(sym) and sym != Value.nil) {
                if (writing and th.rt.symbolPtr(sym).package == th.rt.cl.obj and !th.rt.booting) {
                    _ = th.signal(.package_error, "COMMON-LISP パッケージのシンボルの関数は定義できません", name, Value.unbound);
                    return null;
                }
                return &th.rt.symbolPtr(sym).setf_function;
            }
        }
    }
    _ = th.signal(.type_error, "関数の名前ではありません", name, Value.unbound);
    return null;
}

/// fdefinition 名前（シンボル、または (setf シンボル)）
pub fn fdefinition(th: *Thread, args: []const Value) Value {
    const cell = functionCell(th, args[0], false) orelse return Value.unwind;
    if (cell.* == Value.unbound) return th.signal(.undefined_function, "", args[0], Value.unbound);
    return definitionValue(th, args[0], cell.*);
}

fn notCallable(th: *Thread, _: []const Value) Value {
    return th.signal(.undefined_function, "Cannot call a macro as a function", Value.nil, Value.unbound);
}

fn definitionValue(th: *Thread, name: Value, f: Value) Value {
    if (!isSymbol(name) or !th.rt.symbolPtr(name).hasFlag(@import("../values/object.zig").SymbolFlags.macro) or
        function.kindOfFunction(f) != .closure) return f;
    const c = function.closurePtr(f);
    const info = th.rt.closureInfo(f) catch return th.outOfMemory();
    c.header.flags = 1;
    if (info.marker == Value.nil)
        info.marker = function.makeNative(th.rt, c.codePtr().name, notCallable, 0, function.any_args) catch return th.outOfMemory();
    th.mv_count = 1;
    return info.marker;
}

/// ZILISP-SYSTEM::%SET-FDEFINITION 名前 関数：(setf (fdefinition 名前) 関数)・(setf (symbol-function 名前) 関数) の展開先
pub fn sysSetFdefinition(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (isSymbol(name) and name != Value.nil) {
        const s = th.rt.symbolPtr(name);
        if (s.package == th.rt.cl.obj and !th.rt.booting)
            return th.signal(.package_error, "COMMON-LISP パッケージのシンボルの関数は定義できません", name, Value.unbound);
        // 関数を置くと、マクロではなくなる
        s.header.flags &= ~@import("../values/object.zig").SymbolFlags.macro;
    }
    const cell = functionCell(th, name, true) orelse return Value.unwind;
    if (!args[1].isFunctionPointer()) return th.typeError(args[1], th.rt.syms.function);
    cell.* = args[1];
    return refreshTrace(th, name, args[1]);
}

// Only definitions need to consult TRACE. Calls still go through the usual cell.
pub fn refreshTrace(th: *Thread, name: Value, result: Value) Value {
    if (!th.rt.booting) {
        if (th.rt.findSymbol(th.rt.sys, "*TRACES*")) |entry| {
            if (th.rt.symbolPtr(entry.symbol).value.isCons()) {
                const hook = th.rt.findSymbol(th.rt.sys, "%RETRACE").?.symbol;
                if (th.call(th.rt.symbolPtr(hook).function, &.{name}) == Value.unwind) return Value.unwind;
            }
        }
    }
    th.mv_count = 1;
    return result;
}

// ---------------------------------------------------------------------------
// 多値（Phase 17。§6.3）

/// values：引数を多値にする（関数として呼ばれた場合。(values ...) のフォームはコンパイラが直接の命令にする）
pub fn values(th: *Thread, args: []const Value) Value {
    return @import("../native/rt.zig").values(th, args);
}

/// values-list：リストの要素を多値にする
pub fn valuesList(th: *Thread, args: []const Value) Value {
    var x = args[0];
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) {}
    if (x != Value.nil) return th.typeError(args[0], th.rt.syms.list);
    return th.listToValues(args[0]);
}

const function = @import("../runtime/function.zig");

// Recognize self-evaluating objects, quoted objects and constant variables.
// More general constant folding is optional (CLHS CONSTANTP).
pub fn constantp(th: *Thread, args: []const Value) Value {
    const x = args[0];
    if (isSymbol(x)) return th.rt.boolean(th.rt.symbolPtr(x).hasFlag(@import("../values/object.zig").SymbolFlags.constant));
    if (!x.isCons()) return th.rt.t;
    const c = Runtime.consPtr(x);
    return th.rt.boolean(c.car == th.rt.syms.quote and c.cdr.isCons() and Runtime.consPtr(c.cdr).cdr == Value.nil);
}

pub fn defconstant(th: *Thread, args: []const Value) Value {
    const name = args[0];
    if (!isSymbol(name) or name == Value.nil) return th.typeError(name, th.rt.syms.symbol);
    const sym = th.rt.symbolPtr(name);
    if (sym.package == th.rt.cl.obj or sym.hasFlag(@import("../values/object.zig").SymbolFlags.keyword))
        return th.signal(.program_error, "Cannot redefine constant", name, Value.unbound);
    if (sym.hasFlag(@import("../values/object.zig").SymbolFlags.constant) and !@import("lists.zig").eql2(sym.value, args[1]))
        return th.signal(.simple_error, "Cannot change the value of a constant", name, Value.unbound);
    sym.header.flags |= @import("../values/object.zig").SymbolFlags.constant;
    sym.value = args[1];
    th.mv_count = 1;
    return name;
}

/// Swap the binding without redefining a macro or firing the redefinition hook.
/// Preserve a prior NOTINLINE proclamation when restoring the original function.
pub fn traceCell(th: *Thread, args: []const Value) Value {
    const cell = functionCell(th, args[0], false) orelse return Value.unwind;
    if (!args[1].isFunctionPointer()) return th.typeError(args[1], th.rt.syms.function);
    const name = if (args[0].isCons()) Runtime.consPtr(Runtime.consPtr(args[0]).cdr).car else args[0];
    const sym = th.rt.symbolPtr(name);
    const flag = @import("../values/object.zig").SymbolFlags.notinline;
    const prior = sym.hasFlag(flag);
    if (sym.package == th.rt.cl.obj) {
        if (args.len == 2 or args[2] != Value.nil) sym.header.flags |= flag else sym.header.flags &= ~flag;
    }
    cell.* = args[1];
    th.mv_count = 1;
    return th.rt.boolean(prior);
}

fn tracedEntry(th: *Thread, self: Value, args: [*]const Value, nargs: u32) callconv(.c) Value {
    const info = th.rt.closure_info.get(@intFromPtr(self.pointer())).?;
    return th.call(info.wrapper, args[0..nargs]);
}

/// TRACE keeps the public closure and redirects its entry. Only the wrapper
/// uses the private copy, with the same code and shared captured cells.
pub fn traceClosure(th: *Thread, args: []const Value) Value {
    const f = args[0];
    if (!f.isFunctionPointer()) return th.typeError(f, th.rt.syms.function);
    th.mv_count = 1;
    if (function.kindOfFunction(f) != .closure) return Value.nil;
    const c = function.closurePtr(f);
    if (args.len == 1) {
        if (c.entry == &tracedEntry) return th.signal(.program_error, "Closure already traced", f, Value.unbound);
        return function.makeClosure(th.rt, c.code, c.entry, c.captured()) catch th.outOfMemory();
    }
    if (!args[1].isFunctionPointer() or function.kindOfFunction(args[1]) != .closure or
        function.closurePtr(args[1]).code != c.code) return th.typeError(args[1], th.rt.syms.function);
    const wrapper = if (args.len == 3) args[2] else Value.nil;
    if (wrapper != Value.nil and !wrapper.isFunctionPointer()) return th.typeError(wrapper, th.rt.syms.function);
    const info = th.rt.closureInfo(f) catch return th.outOfMemory();
    c.header.flags = 1;
    info.wrapper = wrapper;
    c.entry = if (wrapper == Value.nil) function.closurePtr(args[1]).entry else &tracedEntry;
    if (wrapper == Value.nil and info.doc == Value.unbound and info.marker == Value.nil) {
        _ = th.rt.closure_info.remove(@intFromPtr(f.pointer()));
        c.header.flags = 0;
    }
    return f;
}

pub fn dispatcher(th: *Thread, args: []const Value) Value {
    if (!@import("generic.zig").isGeneric(args[0])) return th.typeError(args[0], th.rt.syms.function);
    const gf = function.genericPtr(args[0]);
    if (args.len == 2) {
        if (!args[1].isFunctionPointer()) return th.typeError(args[1], th.rt.syms.function);
        gf.dispatcher = args[1];
    }
    th.mv_count = 1;
    return gf.dispatcher;
}

pub fn functionInfo(th: *Thread, args: []const Value) Value {
    const f = args[0];
    if (!f.isFunctionPointer()) return th.typeError(f, th.rt.syms.function);
    th.mv_count = 1;
    switch (function.kindOfFunction(f)) {
        .closure => {
            const c = function.closurePtr(f);
            if (args.len > 1) {
                const info = th.rt.closureInfo(f) catch return th.outOfMemory();
                c.header.flags = 1;
                info.doc = args[1];
                return f;
            }
            th.mv_count = 6;
            th.mv[3] = Value.nil;
            th.mv[4] = Value.nil;
            th.mv[5] = th.rt.boolean(c.codePtr().reads_env);
            th.mv[1] = c.codePtr().lambda_list;
            th.mv[2] = c.codePtr().name;
            if (th.rt.closure_info.get(@intFromPtr(c))) |info| {
                if (info.doc != Value.unbound) return info.doc;
            }
            return c.codePtr().documentation;
        },
        .native_function => {
            const n = function.nativePtr(f);
            th.mv_count = 5;
            th.mv[1] = Value.nil;
            th.mv[2] = n.name;
            th.mv[3] = Value.fromFixnum(n.min_args);
            th.mv[4] = if (n.max_args == function.any_args) Value.nil else Value.fromFixnum(n.max_args);
            return Value.nil;
        },
        .generic_function => {
            th.mv_count = 3;
            th.mv[1] = Runtime.vectorPtr(function.genericPtr(f).descriptor).items()[1];
            th.mv[2] = function.genericPtr(f).name;
            return Value.nil;
        },
        else => unreachable,
    }
}

pub fn disassembly(th: *Thread, args: []const Value) Value {
    const ops = @import("../vm/opcodes.zig");
    const f = args[0];
    th.mv_count = 1;
    if (!f.isFunctionPointer()) return th.typeError(f, th.rt.syms.function);
    if (function.kindOfFunction(f) != .closure) return Value.nil;
    const bc = function.closurePtr(f).codePtr().code();
    if (bc.len == 0) return Value.nil;
    var out = std.Io.Writer.Allocating.init(th.rt.heap.gpa);
    defer out.deinit();
    var ip: usize = 0;
    while (ip < bc.len) {
        const start = ip;
        const wide = bc[ip] == @backingInt(ops.Op.wide);
        if (wide) ip += 1;
        const op: ops.Op = @fromBackingInt(bc[ip]);
        ip += 1;
        out.writer.print("{d: >5}  {s}", .{ start, @tagName(op) }) catch return th.outOfMemory();
        for (ops.operands(op)) |operand| {
            const size = ops.operandSize(operand, wide);
            const n: i64 = switch (operand) {
                .rel => ops.readI32(bc.ptr, ip),
                .s16 => ops.readI16(bc.ptr, ip),
                else => switch (size) {
                    1 => bc[ip],
                    2 => ops.readU16(bc.ptr, ip),
                    else => ops.readU32(bc.ptr, ip),
                },
            };
            out.writer.print(" {d}", .{n}) catch return th.outOfMemory();
            ip += size;
        }
        out.writer.writeByte('\n') catch return th.outOfMemory();
    }
    return th.rt.makeString(out.written()) catch th.outOfMemory();
}

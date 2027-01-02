//! 型の判定（CLHS 4.2・typep。Phase 25）。
//! condition と restart の型は、クラスの記述（zl-sys::%class の属性。boot.lisp の define-condition）の CPL で判定する。
//! 型指定子のうち、教材と標準ライブラリで使うものを判定する。判定できない CL の型指定子は zilisp:unimplemented、
//! 型でないシンボルは simple-error（SBCL 2.6.7 も知らない型指定子はエラー）。
//! set-pprint-dispatch の型指定子（pprint.zig）も、ここで判定する。

const std = @import("std");
const Value = @import("../values/value.zig").Value;
const object = @import("../values/object.zig");
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const arrays = @import("arrays.zig");
const numbers = @import("numbers.zig");
const lists = @import("lists.zig");

pub const Fail = error{Lisp};

fn isSymbol(v: Value) bool {
    return v == Value.nil or (v.isOther() and Runtime.kindOf(v) == .symbol);
}

fn kindOf(v: Value) ?object.ObjKind {
    return if (v.isOther()) Runtime.kindOf(v) else null;
}

fn isList(v: Value) bool {
    return v == Value.nil or v.isCons();
}

/// シンボルの名前（ASCII で、長さ 64 以下のときだけ。型の名前の照合に使う）
pub fn asciiName(rt: *Runtime, s: Value, buf: *[64]u8) ?[]const u8 {
    const str = Runtime.stringPtr(rt.symbolPtr(s).name);
    if (str.width() != 1 or str.length() > buf.len) return null;
    @memcpy(buf[0..str.length()], str.data[0..str.length()]);
    return buf[0..str.length()];
}

inline fn property(rt: *Runtime, name: Value, key: Value) ?Value {
    var p = rt.symbolPtr(name).plist;
    while (p.isCons()) {
        const pair = Runtime.consPtr(p);
        if (!pair.cdr.isCons()) return null;
        const tail = Runtime.consPtr(pair.cdr);
        if (pair.car == key) return tail.car;
        p = tail.cdr;
    }
    return null;
}

/// シンボルの zl-sys::%class 属性にあるクラス記述。
pub fn classOf(rt: *Runtime, name: Value) ?Value {
    if (name == Value.nil or rt.sys_class_key == Value.nil) return null;
    const v = property(rt, name, rt.sys_class_key) orelse return null;
    return if (kindOf(v) == .simple_vector) v else null;
}

fn expander(rt: *Runtime, spec: Value) ?Value {
    const name = if (spec.isCons()) Runtime.consPtr(spec).car else spec;
    if (!isSymbol(name) or name == Value.nil or rt.symbolPtr(name).package == rt.cl.obj) return null;
    const f = property(rt, name, rt.sys_deftype) orelse return null;
    return if (f.isFunctionPointer()) f else null;
}

inline fn checkStack(th: *Thread) Fail!void {
    if (!th.stackOk()) {
        _ = th.stackExhausted("型の展開が深すぎます");
        return error.Lisp;
    }
}

fn cons(th: *Thread, a: Value, d: Value) Fail!Value {
    return th.rt.cons(a, d) catch {
        _ = th.outOfMemory();
        return error.Lisp;
    };
}

/// 外側の deftype だけを展開する。cons などの再帰型は値をたどるまで展開しない。
pub fn typeExpand(th: *Thread, spec: Value) Fail!Value {
    const f = expander(th.rt, spec) orelse return spec;
    try checkStack(th);
    const whole = if (spec.isCons()) spec else try cons(th, spec, Value.nil);
    if (listLen(Runtime.consPtr(whole).cdr) == null) {
        _ = th.signal(.program_error, "DEFTYPE の引数は真リストでなければなりません", spec, Value.unbound);
        return error.Lisp;
    }
    const result = th.call(f, &.{ whole, Value.nil });
    if (result == Value.unwind) return error.Lisp;
    th.mv_count = 1;
    // 循環する展開でも OS スタックの検査が効くようにする。
    return @call(.never_tail, typeExpand, .{ th, result });
}

pub fn typeExpandFn(th: *Thread, args: []const Value) Value {
    return typeExpand(th, args[0]) catch Value.unwind;
}

// 配列・complex の要素型は値に沿って判定できない。形の検査と
// subtypep で同じ展開結果を使う。member の要素や数値の境界は展開しない。
fn hasElementType(name: []const u8) bool {
    return inNames(name, &.{ "ARRAY", "SIMPLE-ARRAY", "VECTOR", "COMPLEX" });
}

fn expandParts(th: *Thread, spec: Value, deep: bool) Fail!Value {
    const expanded = try typeExpand(th, spec);
    if (!expanded.isCons()) return expanded;
    try checkStack(th);
    const c = Runtime.consPtr(expanded);
    if (!isSymbol(c.car) or th.rt.symbolPtr(c.car).package != th.rt.cl.obj) return expanded;
    var buf: [64]u8 = undefined;
    const name = asciiName(th.rt, c.car, &buf) orelse return expanded;
    const all = deep and inNames(name, &.{ "AND", "OR", "NOT", "CONS" });
    if (!all and !hasElementType(name)) return expanded;
    const args = try expandArgs(th, c.cdr, all);
    return if (args == c.cdr) expanded else cons(th, c.car, args);
}

fn expandArgs(th: *Thread, args: Value, all: bool) Fail!Value {
    if (!args.isCons()) return args;
    try checkStack(th);
    const c = Runtime.consPtr(args);
    const part = try expandParts(th, c.car, true);
    const tail = if (all) try expandArgs(th, c.cdr, true) else c.cdr;
    return if (part == c.car and tail == c.cdr) args else cons(th, part, tail);
}

pub fn resultType(th: *Thread, raw: Value) Fail!Value {
    return expandParts(th, raw, false);
}

/// record（condition・restart）か構造体（Phase 26）が、型 name のクラスか、その下位のクラスか
pub fn recordTypep(v: Value, name: Value) bool {
    const class = switch (kindOf(v) orelse return false) {
        .instance => @as(*object.Instance, @ptrCast(@alignCast(v.pointer()))).class,
        .record => @as(*object.Record, @ptrCast(@alignCast(v.pointer()))).class,
        .structure => @as(*object.Structure, @ptrCast(@alignCast(v.pointer()))).class,
        else => return false,
    };
    var x = Runtime.vectorPtr(class).items()[object.record_class_cpl];
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) if (Runtime.consPtr(x).car == name) return true;
    return false;
}

/// Standard classes compare object identity, independently of name aliases.
fn standardClassTypep(v: Value, descriptor: Value) bool {
    const target = Runtime.vectorPtr(descriptor).items()[9];
    if (kindOf(v) != .instance) return false;
    const desc = Runtime.vectorPtr(@import("clos.zig").instance(v).class).items();
    if (desc.len < 16) return false;
    const current = Runtime.vectorPtr(@import("clos.zig").class(desc[9]).descriptor).items();
    var cpl = current[12];
    while (cpl.isCons()) : (cpl = Runtime.consPtr(cpl).cdr) {
        if (Runtime.consPtr(cpl).car == target) return true;
    }
    return false;
}

fn legacyClassTypep(th: *Thread, v: Value, descriptor: Value) Fail!bool {
    if (th.rt.booting) return recordTypep(v, Runtime.vectorPtr(descriptor).items()[0]);
    const sym = (th.rt.findSymbol(th.rt.sys, "%LEGACY-DESCRIPTION-TYPEP") orelse unreachable).symbol;
    const args = [_]Value{ v, descriptor };
    const result = th.call(th.rt.symbolPtr(sym).function, &args);
    if (result == Value.unwind) return error.Lisp;
    return result != Value.nil;
}

/// CLHS の標準の型の名前（Figure 4-2・4-3・4-4 の型・合成の型指定子の先頭）のうち、typep がまだ判定できないもの
const unimplemented_type_names = [_][]const u8{
    "BIT-VECTOR",
    "SIMPLE-BIT-VECTOR",
    "STRUCTURE-OBJECT",
    "STANDARD-OBJECT",
    "CLASS",
    "BUILT-IN-CLASS",
    "STANDARD-CLASS",
    "STRUCTURE-CLASS",
    "GENERIC-FUNCTION",
    "STANDARD-GENERIC-FUNCTION",
    "METHOD",
    "STANDARD-METHOD",
    "METHOD-COMBINATION",
    "LOGICAL-PATHNAME",
    "CONCATENATED-STREAM",
    "ECHO-STREAM",
};

const stream_types = [_][]const u8{ "FILE-STREAM", "STRING-STREAM", "SYNONYM-STREAM", "TWO-WAY-STREAM", "BROADCAST-STREAM" };

fn streamType(v: Value) []const u8 {
    return switch (@import("streams.zig").kindOf(v)) {
        .file, .stdin, .stdout, .stderr => "FILE-STREAM",
        .string_input, .string_output => "STRING-STREAM",
        .synonym => "SYNONYM-STREAM",
        .two_way => "TWO-WAY-STREAM",
        .broadcast => "BROADCAST-STREAM",
        .pretty, .tcp, .tcp_listener => "STREAM",
    };
}

pub fn sysStreamType(th: *Thread, args: []const Value) Value {
    if (kindOf(args[0]) != .stream) return th.typeError(args[0], th.rt.findSymbol(th.rt.cl, "STREAM").?.symbol);
    return th.rt.findSymbol(th.rt.cl, streamType(args[0])).?.symbol;
}

pub fn conditionClassName(rt: *Runtime, spec: Value) bool {
    return rt.symbolPtr(spec).package == rt.sys.obj and spec == (rt.findSymbol(rt.sys, "CONDITION-CLASS") orelse return false).symbol;
}

/// CL 以外の組み込み型。ライブラリや関数の内部ハンドルは含めない。
pub const ForeignType = enum {
    pointer,
    memory,

    pub fn of(v: Value) ?ForeignType {
        return switch (kindOf(v) orelse return null) {
            .foreign_pointer => if (object.ForeignPointer.of(v).role == .data) .pointer else null,
            .foreign_memory => .memory,
            else => null,
        };
    }

    fn name(t: ForeignType) []const u8 {
        return switch (t) {
            .pointer => "FOREIGN-POINTER",
            .memory => "FOREIGN-MEMORY",
        };
    }

    pub fn symbol(t: ForeignType, rt: *Runtime) ?Value {
        const pkg = rt.findPackageGlobal("ZILISP-FFI") orelse return null;
        return (rt.findSymbol(pkg, t.name()) orelse return null).symbol;
    }

    pub fn fromSymbol(rt: *Runtime, spec: Value) ?ForeignType {
        const pkg = rt.findPackageGlobal("ZILISP-FFI") orelse return null;
        if (rt.symbolPtr(spec).package != pkg.obj) return null;
        inline for (.{ ForeignType.pointer, ForeignType.memory }) |t| {
            if (rt.findSymbol(pkg, t.name())) |s| {
                if (s.symbol == spec) return t;
            }
        }
        return null;
    }
};

/// typep が判定できる、単独の型の名前（typep のシンボルの分岐と合わせる）
const atomic_type_names = [_][]const u8{
    "CONS",          "LIST",              "NULL",          "ATOM",          "SYMBOL",             "KEYWORD",
    "BOOLEAN",       "STRING",            "SIMPLE-STRING", "BASE-STRING",   "SIMPLE-BASE-STRING", "CHARACTER",
    "BASE-CHAR",     "STANDARD-CHAR",     "NUMBER",        "REAL",          "COMPLEX",            "INTEGER",
    "FIXNUM",        "BIGNUM",            "BIT",           "UNSIGNED-BYTE", "SIGNED-BYTE",        "RATIO",
    "RATIONAL",      "FLOAT",             "SINGLE-FLOAT",  "SHORT-FLOAT",   "DOUBLE-FLOAT",       "LONG-FLOAT",
    "ARRAY",         "SIMPLE-ARRAY",      "VECTOR",        "SIMPLE-VECTOR", "SEQUENCE",           "HASH-TABLE",
    "FUNCTION",      "COMPILED-FUNCTION", "PATHNAME",      "STREAM",        "PACKAGE",            "READTABLE",
    "EXTENDED-CHAR", "RANDOM-STATE",
};

fn inNames(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// 型指定子の正しさ（CLHS 4.2.3 の形）。ok は判定できる、unimplemented は正しいがまだ判定できない、invalid は型指定子でない
const Validity = enum { ok, unimplemented, invalid };

/// 真リストの長さ（真リストでなければ null）
pub fn listLen(v: Value) ?usize {
    var x = v;
    var n: usize = 0;
    while (x.isCons()) : (x = Runtime.consPtr(x).cdr) n += 1;
    return if (x == Value.nil) n else null;
}

fn nthOf(v: Value, i: usize) Value {
    var x = v;
    var k = i;
    while (k > 0) : (k -= 1) x = Runtime.consPtr(x).cdr;
    return Runtime.consPtr(x).car;
}

/// 正の整数（mod・unsigned-byte の引数）
fn isPositiveInteger(th: *Thread, v: Value) bool {
    if (v.isFixnum()) return v.asFixnum() > 0;
    if (kindOf(v) != .bignum) return false;
    const r = numbers.compare2(th, .gt, v, Value.fromFixnum(0));
    return r != Value.unwind and r != Value.nil;
}

/// 配列の大きさ（* か 0 以上の整数）
fn validSize(th: *Thread, v: Value) bool {
    return isStar(th, v) or (v.isFixnum() and v.asFixnum() >= 0);
}

/// Codex のレビュー P25 6回目 #4：開区間も閉区間も、型ごとの限界の種類を確かめる
fn validBounds(th: *Thread, name: []const u8, args: Value, n: usize) bool {
    if (n > 2) return false;
    for (0..n) |i| {
        var b = nthOf(args, i);
        if (isStar(th, b)) continue;
        if (b.isCons()) {
            if (Runtime.consPtr(b).cdr != Value.nil) return false;
            b = Runtime.consPtr(b).car;
        }
        const valid = if (std.mem.eql(u8, name, "INTEGER"))
            isInteger(b)
        else if (std.mem.eql(u8, name, "RATIONAL"))
            isRational(b)
        else if (inNames(name, &.{ "SINGLE-FLOAT", "SHORT-FLOAT" }))
            b.isSingleFloat()
        else if (inNames(name, &.{ "DOUBLE-FLOAT", "LONG-FLOAT" }))
            kindOf(b) == .double_float
        else
            numbers.toNum(b) != null; // float・real（SBCL 2.6.7 は (float 1 3) も受け付ける）
        if (!valid) return false;
    }
    return true;
}

/// 要素の型など、型指定子の位置（* も許す）
fn validOrStar(th: *Thread, v: Value) Validity {
    return if (isStar(th, v)) .ok else validate(th, v);
}

/// Codex のレビュー P25 6回目 #5：合成の部分も含めて形を検査する（通常の typep の短絡検査とは分ける）
fn completeType(th: *Thread, spec: Value) bool {
    if (validate(th, spec) == .invalid) return false;
    if (!spec.isCons()) return true;
    var buf: [64]u8 = undefined;
    const name = asciiName(th.rt, Runtime.consPtr(spec).car, &buf) orelse return false;
    if (inNames(name, &.{ "AND", "OR", "NOT", "CONS" })) {
        var args = Runtime.consPtr(spec).cdr;
        while (args.isCons()) : (args = Runtime.consPtr(args).cdr) {
            const part = Runtime.consPtr(args).car;
            if (std.mem.eql(u8, name, "CONS") and isStar(th, part)) continue;
            if (!completeType(th, part)) return false;
        }
    }
    return true;
}

/// 構造体のスロットの :type の検査に使える型指定子か（Phase 26）：typep が、どの値に対してもエラーなしで判定できるもの。
/// まだ定義していない型（後で定義する構造体など）や、判定が未実装の型（特殊化した配列）は偽
/// （その間はスロットの型を検査しない）
pub fn slotCheckable(th: *Thread, spec: Value) bool {
    // 再帰型を先にたどらず、値を検査するときにだけ展開する。
    if (expander(th.rt, spec) != null) return true;
    if (!spec.isCons()) return validate(th, spec) == .ok;
    const head = Runtime.consPtr(spec).car;
    if (!isSymbol(head) or th.rt.symbolPtr(head).package != th.rt.cl.obj) return false;
    var buf: [64]u8 = undefined;
    const name = asciiName(th.rt, head, &buf) orelse return false;
    var args = Runtime.consPtr(spec).cdr;
    if (hasElementType(name) and args.isCons() and expander(th.rt, Runtime.consPtr(args).car) != null) return true;
    if (validate(th, spec) != .ok) return false;
    if (inNames(name, &.{ "AND", "OR", "NOT", "CONS" })) {
        while (args.isCons()) : (args = Runtime.consPtr(args).cdr) {
            const part = Runtime.consPtr(args).car;
            if (std.mem.eql(u8, name, "CONS") and isStar(th, part)) continue;
            if (!slotCheckable(th, part)) return false;
        }
        return true;
    }
    if (std.mem.eql(u8, name, "SATISFIES")) return false; // 呼ぶ関数がエラーになりうる
    if (inNames(name, &.{ "VECTOR", "ARRAY", "SIMPLE-ARRAY" })) {
        // 要素の型は *・t・character だけ（ほかは特殊化した配列がないので未実装）
        if (!args.isCons()) return true;
        const etype = Runtime.consPtr(args).car;
        if (isStar(th, etype) or etype == th.rt.t) return true;
        if (!isSymbol(etype)) return false;
        const en = asciiName(th.rt, etype, &buf) orelse return false;
        return th.rt.symbolPtr(etype).package == th.rt.cl.obj and std.mem.eql(u8, en, "CHARACTER");
    }
    return true;
}

fn validComplexPart(th: *Thread, spec: Value) Validity {
    if (isStar(th, spec)) return .ok;
    if (!completeType(th, spec)) return .invalid;
    return switch (@import("subtypes.zig").subtype(th, spec, th.rt.syms.real, true) catch return .unimplemented) {
        .yes => .ok,
        .no => .invalid,
        .unknown => .unimplemented,
    };
}

/// 型指定子 spec の正しさ。値は判定せず、形だけを見る（Codex のレビュー P25 5回目 #3〜#5）
pub fn validate(th: *Thread, spec: Value) Validity {
    const rt = th.rt;
    if (kindOf(spec) == .class) return .ok;
    if (spec == rt.t or spec == Value.nil) return .ok;
    var buf: [64]u8 = undefined;
    if (isSymbol(spec)) {
        if (classOf(rt, spec) != null or conditionClassName(rt, spec)) return .ok;
        if (rt.symbolPtr(spec).package != rt.cl.obj) return if (ForeignType.fromSymbol(rt, spec) != null) .ok else .invalid;
        const name = asciiName(rt, spec, &buf) orelse return .invalid;
        if (inNames(name, &atomic_type_names) or inNames(name, &.{ "CLASS", "STANDARD-CLASS", "BUILT-IN-CLASS", "STRUCTURE-CLASS", "STANDARD-OBJECT", "GENERIC-FUNCTION", "STANDARD-GENERIC-FUNCTION", "METHOD", "STANDARD-METHOD" })) return .ok;
        if (inNames(name, &stream_types)) return .ok;
        if (inNames(name, &unimplemented_type_names)) return .unimplemented;
        return .invalid;
    }
    if (!spec.isCons()) return .invalid;
    const head = Runtime.consPtr(spec).car;
    const args = Runtime.consPtr(spec).cdr;
    const n = listLen(args) orelse return .invalid;
    if (!isSymbol(head) or head == Value.nil or rt.symbolPtr(head).package != rt.cl.obj) return .invalid;
    const hn = asciiName(rt, head, &buf) orelse return .invalid;
    const eq = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    // Codex のレビュー P25 6回目 #3：外側の形は常に検査し、部分の型は判定に使うときだけ検査する
    if (eq(hn, "AND") or eq(hn, "OR")) return .ok;
    if (eq(hn, "NOT")) return if (n == 1) .ok else .invalid;
    if (eq(hn, "MEMBER")) return .ok;
    if (eq(hn, "EQL")) return if (n == 1) .ok else .invalid;
    if (eq(hn, "SATISFIES")) return if (n == 1 and isSymbol(nthOf(args, 0))) .ok else .invalid;
    if (eq(hn, "CONS")) return if (n <= 2) .ok else .invalid;
    if (eq(hn, "INTEGER") or eq(hn, "RATIONAL") or eq(hn, "REAL") or eq(hn, "FLOAT") or eq(hn, "SINGLE-FLOAT") or
        eq(hn, "SHORT-FLOAT") or eq(hn, "DOUBLE-FLOAT") or eq(hn, "LONG-FLOAT"))
        return if (validBounds(th, hn, args, n)) .ok else .invalid;
    if (eq(hn, "MOD")) return if (n == 1 and isPositiveInteger(th, nthOf(args, 0))) .ok else .invalid;
    if (eq(hn, "UNSIGNED-BYTE") or eq(hn, "SIGNED-BYTE")) {
        if (n == 0) return .ok;
        const b = nthOf(args, 0);
        return if (n == 1 and (isStar(th, b) or isPositiveInteger(th, b))) .ok else .invalid;
    }
    if (eq(hn, "SIMPLE-VECTOR") or eq(hn, "STRING") or eq(hn, "SIMPLE-STRING") or eq(hn, "BASE-STRING") or
        eq(hn, "SIMPLE-BASE-STRING"))
        return if (n == 0 or (n == 1 and validSize(th, nthOf(args, 0)))) .ok else .invalid;
    if (eq(hn, "BIT-VECTOR") or eq(hn, "SIMPLE-BIT-VECTOR"))
        return if (n == 0 or (n == 1 and validSize(th, nthOf(args, 0)))) .unimplemented else .invalid;
    if (eq(hn, "VECTOR")) {
        if (n > 2) return .invalid;
        if (n == 2 and !validSize(th, nthOf(args, 1))) return .invalid;
        return if (n >= 1) validOrStar(th, nthOf(args, 0)) else .ok;
    }
    if (eq(hn, "ARRAY") or eq(hn, "SIMPLE-ARRAY")) {
        if (n > 2) return .invalid;
        if (n == 2) {
            const d = nthOf(args, 1);
            if (!validSize(th, d)) {
                const dn = listLen(d) orelse return .invalid;
                for (0..dn) |i| if (!validSize(th, nthOf(d, i))) return .invalid;
            }
        }
        return if (n >= 1) validOrStar(th, nthOf(args, 0)) else .ok;
    }
    if (eq(hn, "COMPLEX")) {
        if (n > 1) return .invalid;
        return if (n == 0) .ok else validComplexPart(th, nthOf(args, 0));
    }
    return .invalid;
}

/// 未知の名前と、既知の型指定子の引数の誤りを区別する。
pub fn validTypeShapeP(th: *Thread, args: []const Value) Value {
    return th.rt.boolean(validate(th, args[0]) != .invalid);
}

pub fn declarationTypeP(th: *Thread, args: []const Value) Value {
    const id = args[0];
    if (!isSymbol(id)) return Value.nil;
    const rt = th.rt;
    if (id == Value.nil or classOf(rt, id) != null or expander(rt, id) != null) return rt.boolean(true);
    if (rt.symbolPtr(id).package != rt.cl.obj) return rt.boolean(ForeignType.fromSymbol(rt, id) != null);
    var buf: [64]u8 = undefined;
    return rt.boolean(knownTypeName(asciiName(rt, id, &buf) orelse return Value.nil));
}

pub fn knownTypeName(name: []const u8) bool {
    return inNames(name, &atomic_type_names) or inNames(name, &stream_types) or
        inNames(name, &unimplemented_type_names) or
        inNames(name, &.{ "T", "NIL", "*", "AND", "OR", "NOT", "EQL", "MEMBER", "MOD", "SATISFIES", "VALUES" });
}

/// 判定できない型指定子：形の正しい標準の型でまだ判定できないものは zilisp:unimplemented、型でないシンボル・形の誤りは
/// simple-error（SBCL 2.6.7 もエラー。Codex のレビュー P25 4回目 #2・5回目 #4：名前だけで未実装にしない）
pub fn unknown(th: *Thread, spec: Value) Fail {
    if (validate(th, spec) == .unimplemented) return unimplemented(th, spec);
    _ = th.signal(.simple_error, "型指定子ではありません", spec, Value.unbound);
    return error.Lisp;
}

/// 型指定子としては正しいが、まだ判定できない（特殊化した配列の要素の型など）
fn unimplemented(th: *Thread, spec: Value) Fail {
    _ = th.signal(.unimplemented, "この型指定子は未実装です", spec, Value.unbound);
    return error.Lisp;
}

pub fn isInteger(v: Value) bool {
    return v.isFixnum() or kindOf(v) == .bignum;
}

fn isRational(v: Value) bool {
    return isInteger(v) or kindOf(v) == .ratio;
}

fn isFloat(v: Value) bool {
    return v.isSingleFloat() or kindOf(v) == .double_float;
}

/// (型 下限 上限) の範囲。限界は * か数か (数)（その数を含まない）
fn inRange(th: *Thread, v: Value, args: Value) Fail!bool {
    var x = args;
    var i: usize = 0;
    while (x.isCons() and i < 2) : ({
        x = Runtime.consPtr(x).cdr;
        i += 1;
    }) {
        var bound = Runtime.consPtr(x).car;
        if (isStar(th, bound)) continue;
        var exclusive = false;
        if (bound.isCons()) {
            exclusive = true;
            bound = Runtime.consPtr(bound).car;
        }
        if (numbers.toNum(bound) == null) return unknown(th, args);
        const r = if (i == 0)
            (if (exclusive) numbers.compare2(th, .gt, v, bound) else numbers.compare2(th, .ge, v, bound))
        else
            (if (exclusive) numbers.compare2(th, .lt, v, bound) else numbers.compare2(th, .le, v, bound));
        if (r == Value.unwind) return error.Lisp;
        if (r == Value.nil) return false;
    }
    return true;
}

pub fn isStar(th: *Thread, v: Value) bool {
    return v == (th.rt.findSymbol(th.rt.cl, "*") orelse return false).symbol;
}

/// ベクタ・配列の要素の型の指定が、置き場所 data の要素の型と合うか（* は何でもよい）
fn elementTypeMatches(th: *Thread, data: Value, etype: Value) Fail!bool {
    if (isStar(th, etype)) return true;
    const chars = arrays.isSimpleString(data);
    if (etype == th.rt.t) return !chars;
    var buf: [64]u8 = undefined;
    if (isSymbol(etype) and etype != Value.nil and th.rt.symbolPtr(etype).package == th.rt.cl.obj) {
        if (asciiName(th.rt, etype, &buf)) |name| {
            if (std.mem.eql(u8, name, "CHARACTER")) return chars;
            // Zilisp の文字列の要素の型はいつも character（base-string はない。base-string の判定と同じく偽。
            // Codex のレビュー P25 7回目 #3）
            if (std.mem.eql(u8, name, "BASE-CHAR")) return false;
        }
    }
    // 正しい型指定子（fixnum・(unsigned-byte 8) など）の要素の型は、特殊化した配列がないので未実装。それ以外は型指定子の誤り
    // （Codex のレビュー P25 5回目 #3）
    // and・or などの部分も確かめる（validate は外側の形だけを見る）
    if (completeType(th, etype)) return unimplemented(th, etype);
    return unknown(th, etype);
}

/// 配列の大きさの指定（* か長さ）が合うか
fn sizeMatches(th: *Thread, len: usize, size: Value) Fail!bool {
    if (isStar(th, size)) return true;
    if (size.isFixnum()) return size.asFixnum() >= 0 and @as(usize, @intCast(size.asFixnum())) == len;
    // (長さ) の形の次元のリスト（1 次元）
    if (size.isCons() and Runtime.consPtr(size).cdr == Value.nil) return sizeMatches(th, len, Runtime.consPtr(size).car);
    return unknown(th, size);
}

fn arrayRank(v: Value) ?usize {
    return switch (kindOf(v) orelse return null) {
        .simple_vector, .string => 1,
        .array => Runtime.arrayPtr(v).header.len,
        else => null,
    };
}

fn isSimpleArray(v: Value) bool {
    if (arrays.isSimpleVector(v) or arrays.isSimpleString(v)) return true;
    // 多次元の配列は、fill-pointer も adjustable もなければ単純とみなす（SBCL 2.6.7 と同じ）
    if (kindOf(v) == .array) {
        const a = Runtime.arrayPtr(v);
        return a.header.len != 1 and a.header.flags & (object.Array.adjustable | object.Array.has_fill_pointer) == 0;
    }
    return false;
}

/// v が型 spec か。判定できない型指定子はエラー（error.Lisp。th にエラーを記録済み）
pub fn typep(th: *Thread, v: Value, spec: Value) Fail!bool {
    const rt = th.rt;
    if (kindOf(spec) == .class) {
        const descriptor = @import("clos.zig").class(spec).descriptor;
        const desc = Runtime.vectorPtr(descriptor).items();
        const name = desc[0];
        if (desc.len >= 16 and name != (rt.findSymbol(rt.cl, "STANDARD-OBJECT") orelse unreachable).symbol)
            return standardClassTypep(v, descriptor);
        if (@import("clos.zig").class(spec).header.aux == 2 or @import("clos.zig").class(spec).header.aux == 3)
            return legacyClassTypep(th, v, descriptor);
        return typep(th, v, name);
    }
    if (spec == rt.t) return true;
    if (spec == Value.nil) return false;
    if (isSymbol(spec)) {
        // 再定義できない CL の型は、起動時に保持したシンボルを直接比較する。
        const y = &rt.syms;
        if (spec == y.cons) return v.isCons();
        if (spec == y.list) return isList(v);
        if (spec == y.null) return v == Value.nil;
        if (spec == y.symbol) return isSymbol(v);
        if (spec == y.integer) return isInteger(v);
        if (spec == y.real) return numbers.toNum(v) != null;
        if (spec == y.number) return numbers.isNumber(v);
        if (spec == y.@"simple-vector") return kindOf(v) == .simple_vector;
        if (spec == y.function) return v.isFunctionPointer();
        if (classOf(rt, spec)) |descriptor| {
            const desc = Runtime.vectorPtr(descriptor).items();
            if (desc.len >= 16) {
                if (desc[0] == (rt.findSymbol(rt.cl, "STANDARD-OBJECT") orelse unreachable).symbol)
                    return typep(th, v, desc[0]);
                return standardClassTypep(v, descriptor);
            }
            // Built-in names cannot be rebound. All record/structure aliases
            // use identity snapshots instead of recursively resolving names.
            if (rt.symbolPtr(desc[0]).package == rt.cl.obj and classOf(rt, desc[0]) == null)
                return typep(th, v, desc[0]);
            return legacyClassTypep(th, v, descriptor);
        }
        if (conditionClassName(rt, spec)) return kindOf(v) == .class and @import("clos.zig").class(v).header.aux == 3;
        if (rt.symbolPtr(spec).package != rt.cl.obj) {
            if (ForeignType.fromSymbol(rt, spec)) |t| return ForeignType.of(v) == t;
            return derivedTypep(th, v, spec);
        }
        var buf: [64]u8 = undefined;
        const name = asciiName(rt, spec, &buf) orelse return unknown(th, spec);
        if (std.mem.eql(u8, name, "GENERIC-FUNCTION") or std.mem.eql(u8, name, "STANDARD-GENERIC-FUNCTION")) return @import("generic.zig").isGeneric(v);
        if (std.mem.eql(u8, name, "METHOD") or std.mem.eql(u8, name, "STANDARD-METHOD")) return kindOf(v) == .method;
        if (std.mem.eql(u8, name, "STANDARD-OBJECT")) return (kindOf(v) == .instance and @import("clos.zig").instance(v).header.flags & 1 == 0) or kindOf(v) == .class or kindOf(v) == .method or @import("generic.zig").isGeneric(v);
        if (std.mem.eql(u8, name, "CLASS")) return kindOf(v) == .class;
        if (std.mem.eql(u8, name, "STANDARD-CLASS")) return kindOf(v) == .class and @import("clos.zig").class(v).header.aux == 0;
        if (std.mem.eql(u8, name, "BUILT-IN-CLASS")) return kindOf(v) == .class and @import("clos.zig").class(v).header.aux == 1;
        if (std.mem.eql(u8, name, "STRUCTURE-CLASS")) return kindOf(v) == .class and @import("clos.zig").class(v).header.aux == 2;
        const kind = kindOf(v);
        const Is = struct {
            fn eq(n: []const u8, s: []const u8) bool {
                return std.mem.eql(u8, n, s);
            }
        };
        if (Is.eq(name, "ATOM")) return !v.isCons();
        if (Is.eq(name, "KEYWORD")) return kind == .symbol and rt.symbolPtr(v).package == rt.keyword.obj;
        if (Is.eq(name, "BOOLEAN")) return v == Value.nil or v == rt.t;
        if (Is.eq(name, "STRING")) return arrays.isStringLike(v);
        if (Is.eq(name, "SIMPLE-STRING")) return arrays.isSimpleString(v);
        if (Is.eq(name, "BASE-STRING") or Is.eq(name, "SIMPLE-BASE-STRING")) {
            // 幅 1 バイトの文字列（SBCL 2.6.7 の base-string は ASCII の文字だけを持てる。Zilisp は幅で区別しない）
            return false;
        }
        if (Is.eq(name, "CHARACTER")) return v.isChar();
        if (Is.eq(name, "BASE-CHAR")) return v.isChar() and v.asChar() < 128;
        if (Is.eq(name, "EXTENDED-CHAR")) return v.isChar() and v.asChar() >= 128;
        if (Is.eq(name, "STANDARD-CHAR")) return v.isChar() and (v.asChar() == '\n' or (v.asChar() >= ' ' and v.asChar() <= '~'));
        if (Is.eq(name, "COMPLEX")) return kind == .complex;
        if (Is.eq(name, "RANDOM-STATE")) return kind == .random_state;
        if (Is.eq(name, "FIXNUM")) return v.isFixnum();
        if (Is.eq(name, "BIGNUM")) return kind == .bignum;
        if (Is.eq(name, "BIT")) return v.isFixnum() and (v.asFixnum() == 0 or v.asFixnum() == 1);
        if (Is.eq(name, "UNSIGNED-BYTE")) {
            if (!isInteger(v)) return false;
            const r = numbers.compare2(th, .ge, v, Value.fromFixnum(0));
            if (r == Value.unwind) return error.Lisp;
            return r != Value.nil;
        }
        if (Is.eq(name, "SIGNED-BYTE")) return isInteger(v);
        if (Is.eq(name, "RATIO")) return kind == .ratio;
        if (Is.eq(name, "RATIONAL")) return isRational(v);
        if (Is.eq(name, "FLOAT")) return isFloat(v);
        if (Is.eq(name, "SINGLE-FLOAT") or Is.eq(name, "SHORT-FLOAT")) return v.isSingleFloat();
        if (Is.eq(name, "DOUBLE-FLOAT") or Is.eq(name, "LONG-FLOAT")) return kind == .double_float;
        if (Is.eq(name, "ARRAY")) return arrayRank(v) != null;
        if (Is.eq(name, "SIMPLE-ARRAY")) return isSimpleArray(v);
        if (Is.eq(name, "VECTOR")) return arrays.vectorView(v) != null;
        if (Is.eq(name, "SEQUENCE")) return isList(v) or arrays.vectorView(v) != null;
        if (Is.eq(name, "HASH-TABLE")) return kind == .hash_table;
        if (Is.eq(name, "COMPILED-FUNCTION")) return v.isFunctionPointer();
        if (Is.eq(name, "PATHNAME")) return kind == .pathname;
        if (Is.eq(name, "STREAM")) return kind == .stream;
        if (inNames(name, &stream_types)) return kind == .stream and Is.eq(name, streamType(v));
        if (Is.eq(name, "PACKAGE")) return kind == .package;
        if (Is.eq(name, "READTABLE")) return kind == .readtable;
        return unknown(th, spec);
    }
    if (!spec.isCons()) return unknown(th, spec);
    try checkStack(th);
    const head = Runtime.consPtr(spec).car;
    const args = Runtime.consPtr(spec).cdr;
    if (!isSymbol(head) or rt.symbolPtr(head).package != rt.cl.obj) return derivedTypep(th, v, spec);
    var buf: [64]u8 = undefined;
    const hn = asciiName(rt, head, &buf) orelse return unknown(th, spec);
    const Is = struct {
        fn eq(n: []const u8, s: []const u8) bool {
            return std.mem.eql(u8, n, s);
        }
    };
    if (hasElementType(hn)) {
        const expanded = try resultType(th, spec);
        if (expanded != spec) return typep(th, v, expanded);
    }
    // 短絡する型でも外側の真リストと引数の数は先に確かめる。
    if (validate(th, spec) == .invalid) return unknown(th, spec);
    const first: ?Value = if (args.isCons()) Runtime.consPtr(args).car else null;
    const second: ?Value = if (args.isCons() and Runtime.consPtr(args).cdr.isCons()) Runtime.consPtr(Runtime.consPtr(args).cdr).car else null;
    if (Is.eq(hn, "CONS")) {
        if (!v.isCons()) return false;
        if (first) |a| if (!isStar(th, a) and !(try typep(th, Runtime.consPtr(v).car, a))) return false;
        if (second) |d| if (!isStar(th, d) and !(try typep(th, Runtime.consPtr(v).cdr, d))) return false;
        return true;
    }
    if (Is.eq(hn, "MEMBER")) {
        var x = args;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) if (lists.eql2(v, Runtime.consPtr(x).car)) return true;
        return false;
    }
    if (Is.eq(hn, "EQL")) return first != null and lists.eql2(v, first.?);
    if (Is.eq(hn, "AND")) {
        var x = args;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) if (!(try typep(th, v, Runtime.consPtr(x).car))) return false;
        return true;
    }
    if (Is.eq(hn, "OR")) {
        var x = args;
        while (x.isCons()) : (x = Runtime.consPtr(x).cdr) if (try typep(th, v, Runtime.consPtr(x).car)) return true;
        return false;
    }
    if (Is.eq(hn, "NOT")) return !(try typep(th, v, first orelse return unknown(th, spec)));
    if (Is.eq(hn, "SATISFIES")) {
        var argv: [1]Value = .{v};
        const r = th.call(first orelse return unknown(th, spec), &argv);
        if (r == Value.unwind) return error.Lisp;
        // 述語の値の個数を残さない（印字・format の値に混ざる。Codex のレビュー P25 14回目）
        th.mv_count = 1;
        return r != Value.nil;
    }
    if (Is.eq(hn, "INTEGER")) return isInteger(v) and try inRange(th, v, args);
    if (Is.eq(hn, "RATIONAL")) return isRational(v) and try inRange(th, v, args);
    if (Is.eq(hn, "REAL")) return numbers.toNum(v) != null and try inRange(th, v, args);
    if (Is.eq(hn, "FLOAT")) return isFloat(v) and try inRange(th, v, args);
    if (Is.eq(hn, "SINGLE-FLOAT") or Is.eq(hn, "SHORT-FLOAT")) return v.isSingleFloat() and try inRange(th, v, args);
    if (Is.eq(hn, "DOUBLE-FLOAT") or Is.eq(hn, "LONG-FLOAT")) return kindOf(v) == .double_float and try inRange(th, v, args);
    if (Is.eq(hn, "MOD")) {
        const n = first orelse return unknown(th, spec);
        if (!isInteger(n)) return unknown(th, spec);
        if (!isInteger(v)) return false;
        const lo = numbers.compare2(th, .ge, v, Value.fromFixnum(0));
        if (lo == Value.unwind) return error.Lisp;
        const hi = numbers.compare2(th, .lt, v, n);
        if (hi == Value.unwind) return error.Lisp;
        return lo != Value.nil and hi != Value.nil;
    }
    if (Is.eq(hn, "UNSIGNED-BYTE") or Is.eq(hn, "SIGNED-BYTE")) {
        if (!isInteger(v)) return false;
        const n = first orelse return typep(th, v, head);
        if (isStar(th, n)) return typep(th, v, head);
        if (!n.isFixnum() or n.asFixnum() < 1) return unknown(th, spec);
        // 整数の長さ（integer-length）で判定する
        var argv: [1]Value = .{v};
        const len = numbers.integerLength(th, &argv);
        if (len == Value.unwind) return error.Lisp;
        const bits = n.asFixnum();
        if (Is.eq(hn, "UNSIGNED-BYTE")) {
            const sign = numbers.compare2(th, .ge, v, Value.fromFixnum(0));
            if (sign == Value.unwind) return error.Lisp;
            return sign != Value.nil and len.asFixnum() <= bits;
        }
        return len.asFixnum() < bits;
    }
    if (Is.eq(hn, "VECTOR") or Is.eq(hn, "SIMPLE-VECTOR") or Is.eq(hn, "STRING") or Is.eq(hn, "SIMPLE-STRING")) {
        const view = arrays.vectorView(v) orelse return false;
        // 型指定子の大きさは配列の次元の大きさ（fill-pointer ではない。CLHS 15.1.2.2）
        const dim = if (kindOf(v) == .array) Runtime.arrayPtr(v).dims()[0] else arrays.storageLen(v);
        if (Is.eq(hn, "SIMPLE-VECTOR")) {
            if (kindOf(v) != .simple_vector) return false;
            return if (first) |s| try sizeMatches(th, dim, s) else true;
        }
        if (Is.eq(hn, "STRING")) {
            if (!arrays.isStringLike(v)) return false;
            return if (first) |s| try sizeMatches(th, dim, s) else true;
        }
        if (Is.eq(hn, "SIMPLE-STRING")) {
            if (!arrays.isSimpleString(v)) return false;
            return if (first) |s| try sizeMatches(th, dim, s) else true;
        }
        if (first) |e| if (!(try elementTypeMatches(th, view.data, e))) return false;
        if (second) |s| if (!(try sizeMatches(th, dim, s))) return false;
        return true;
    }
    if (Is.eq(hn, "ARRAY") or Is.eq(hn, "SIMPLE-ARRAY")) {
        if (Is.eq(hn, "SIMPLE-ARRAY") and !isSimpleArray(v)) return false;
        const rank = arrayRank(v) orelse return false;
        if (first) |e| if (!(try elementTypeMatches(th, arrays.dataOf(v), e))) return false;
        if (second) |d| {
            if (isStar(th, d)) return true;
            if (d.isFixnum()) return d.asFixnum() >= 0 and @as(usize, @intCast(d.asFixnum())) == rank;
            // 次元のリスト：各次元の大きさ（* か整数）
            var dims_buf: [1]usize = undefined;
            const dims: []const usize = if (kindOf(v) == .array) Runtime.arrayPtr(v).dims() else blk: {
                dims_buf[0] = arrays.storageLen(v);
                break :blk &dims_buf;
            };
            var x = d;
            var i: usize = 0;
            while (x.isCons()) : ({
                x = Runtime.consPtr(x).cdr;
                i += 1;
            }) {
                if (i >= dims.len) return false;
                if (!(try sizeMatches(th, dims[i], Runtime.consPtr(x).car))) return false;
            }
            return i == dims.len;
        }
        return true;
    }
    if (Is.eq(hn, "COMPLEX")) {
        switch (validate(th, spec)) {
            .invalid => return unknown(th, spec),
            .unimplemented => return unimplemented(th, spec),
            .ok => {},
        }
        if (kindOf(v) != .complex) return false;
        if (first == null or isStar(th, first.?)) return true;
        const part = try upgradePart(th, first.?);
        const z = Runtime.complexPtr(v);
        return try typep(th, z.real, part) and try typep(th, z.imag, part);
    }
    if (Is.eq(hn, "BASE-STRING") or Is.eq(hn, "SIMPLE-BASE-STRING")) {
        return switch (validate(th, spec)) {
            .ok => false,
            .unimplemented => unimplemented(th, spec),
            .invalid => unknown(th, spec),
        };
    }
    return unknown(th, spec);
}

// ---------------------------------------------------------------------------
// Lisp の関数

fn derivedTypep(th: *Thread, v: Value, spec: Value) Fail!bool {
    const expanded = try typeExpand(th, spec);
    if (expanded == spec) return unknown(th, spec);
    return @call(.never_tail, typep, .{ th, v, expanded });
}

/// (typep 値 型 &optional 環境)
pub fn typepFn(th: *Thread, args: []const Value) Value {
    const r = typep(th, args[0], args[1]) catch return Value.unwind;
    th.mv_count = 1;
    return th.rt.boolean(r);
}

pub fn upgradePart(th: *Thread, spec: Value) Fail!Value {
    const subtype = @import("subtypes.zig").subtype;
    if (try subtype(th, spec, Value.nil, true) == .yes) return Value.nil;
    const rt = th.rt;
    const only_zero = lists.list(th, &.{ rt.findSymbol(rt.cl, "EQL").?.symbol, Value.fromFixnum(0) });
    if (only_zero == Value.unwind) return error.Lisp;
    if (try subtype(th, spec, only_zero, true) == .yes) {
        const z = Value.fromFixnum(0);
        const empty = lists.list(th, &.{ rt.syms.integer, z, z });
        if (empty == Value.unwind) return error.Lisp;
        return empty;
    }
    for ([_][]const u8{ "RATIONAL", "SINGLE-FLOAT", "DOUBLE-FLOAT", "FLOAT", "REAL" }) |name| {
        const t = rt.findSymbol(rt.cl, name).?.symbol;
        if (try subtype(th, spec, t, true) != .yes) continue;
        if (t != rt.syms.real) return t;
        const rational = rt.findSymbol(rt.cl, "RATIONAL").?.symbol;
        for ([_][]const u8{ "SINGLE-FLOAT", "DOUBLE-FLOAT" }) |f| {
            const union_type = lists.list(th, &.{ rt.findSymbol(rt.cl, "OR").?.symbol, rt.findSymbol(rt.cl, f).?.symbol, rational });
            if (union_type == Value.unwind) return error.Lisp;
            if (try subtype(th, spec, union_type, true) == .yes) return union_type;
        }
        return t;
    }
    return spec;
}

pub fn upgradedComplexPartType(th: *Thread, args: []const Value) Value {
    const spec = resultType(th, args[0]) catch return Value.unwind;
    if (isStar(th, spec) or validComplexPart(th, spec) != .ok) return th.signal(.simple_error, "複素数の部分型は実数の下位型に限ります", spec, Value.unbound);
    return upgradePart(th, spec) catch Value.unwind;
}

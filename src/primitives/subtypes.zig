//! SUBTYPEP は A ∩ ¬B の充足可能性を調べる。符号付きの節点で補集合を表し、
//! 分配は必要な枝だけで行う。各枝の共通部分を、互いに素な種類ごとに解く。
//! 未知の述語は枝を空にする根拠にも、反例の根拠にもしない。
const std = @import("std");
const values = @import("../values/value.zig");
const Value = values.Value;
const Runtime = @import("../runtime/runtime.zig").Runtime;
const Thread = @import("../runtime/thread.zig").Thread;
const types = @import("types.zig");
const numbers = @import("numbers.zig");
const lists = @import("lists.zig");
const clos = @import("clos.zig");
const function = @import("../runtime/function.zig");

const nil = Value.nil;
const fix = Value.fromFixnum;
const Fail = error{ Lisp, Limit };
const Result = enum { yes, no, unknown };

fn either(a: Result, b: Result) Result {
    if (a == .yes or b == .yes) return .yes;
    return if (a == .unknown or b == .unknown) .unknown else .no;
}

fn both(a: Result, b: Result) Result {
    if (a == .no or b == .no) return .no;
    return if (a == .unknown or b == .unknown) .unknown else .yes;
}

fn checked(v: Value) Fail!Value {
    return if (v == Value.unwind) error.Lisp else v;
}

fn car(x: Value) Value {
    return Runtime.consPtr(x).car;
}

fn cdr(x: Value) Value {
    return Runtime.consPtr(x).cdr;
}

fn contains(xs: Value, x: Value) bool {
    var p = xs;
    while (p.isCons()) : (p = cdr(p)) if (car(p) == x) return true;
    return false;
}

const Kind = enum {
    null_value,
    truth,
    keyword,
    symbol,
    pair,
    standard,
    ascii,
    extended,
    integer,
    ratio,
    single,
    double,
    simple_text,
    text,
    simple_vec,
    vec,
    simple_chars,
    chars,
    simple_array,
    array,
    function,
    generic,
    method,
    instance,
    standard_class,
    builtin_class,
    structure_class,
    condition_class,
    structure,
    condition,
    restart,
    hash,
    package,
    pathname,
    readtable,
    file,
    string_stream,
    broadcast,
    synonym,
    two_way,
    pretty,
    complex,
    complex_single,
    complex_double,
    random_state,
    simple_empty_vec,
    empty_vec,
    foreign_pointer,
    foreign_memory,
    other,
};

const Mask = u64;
fn bit(k: Kind) Mask {
    return @as(Mask, 1) << @backingInt(k);
}
const all = (bit(.other) << 1) - 1;
const boolean = bit(.null_value) | bit(.truth);
const list = bit(.pair) | bit(.null_value);
const base = bit(.standard) | bit(.ascii);
const int = bit(.integer);
const rational = int | bit(.ratio);
const floats = bit(.single) | bit(.double);
const real = rational | floats;
const complexes = bit(.complex) | bit(.complex_single) | bit(.complex_double);
const strings = bit(.simple_text) | bit(.text);
const vectors = strings | bit(.vec) | bit(.simple_vec);
const empty_vectors = bit(.simple_empty_vec) | bit(.empty_vec);
const characters = strings | bit(.simple_chars) | bit(.chars);
const simple = bit(.simple_text) | bit(.simple_vec) | bit(.simple_chars) | bit(.simple_array);
const arrays = vectors | characters | simple | bit(.array);
const classes = bit(.standard_class) | bit(.builtin_class) | bit(.structure_class) | bit(.condition_class);

const names = std.StaticStringMap(Mask).initComptime(.{
    .{ "ATOM", all & ~bit(.pair) },
    .{ "CONS", bit(.pair) },
    .{ "LIST", list },
    .{ "NULL", bit(.null_value) },
    .{ "SYMBOL", boolean | bit(.keyword) | bit(.symbol) },
    .{ "KEYWORD", bit(.keyword) },
    .{ "BOOLEAN", boolean },
    .{ "CHARACTER", base | bit(.extended) },
    .{ "BASE-CHAR", base },
    .{ "STANDARD-CHAR", bit(.standard) },
    .{ "EXTENDED-CHAR", bit(.extended) },
    .{ "NUMBER", real | complexes },
    .{ "REAL", real },
    .{ "RATIONAL", rational },
    .{ "INTEGER", int },
    .{ "SIGNED-BYTE", int },
    .{ "UNSIGNED-BYTE", int },
    .{ "FIXNUM", int },
    .{ "BIGNUM", int },
    .{ "BIT", int },
    .{ "MOD", int },
    .{ "RATIO", bit(.ratio) },
    .{ "FLOAT", floats },
    .{ "SINGLE-FLOAT", bit(.single) },
    .{ "SHORT-FLOAT", bit(.single) },
    .{ "DOUBLE-FLOAT", bit(.double) },
    .{ "LONG-FLOAT", bit(.double) },
    .{ "COMPLEX", complexes },
    .{ "RANDOM-STATE", bit(.random_state) },
    .{ "BASE-STRING", 0 },
    .{ "SIMPLE-BASE-STRING", 0 },
    .{ "ARRAY", arrays },
    .{ "SIMPLE-ARRAY", simple },
    .{ "VECTOR", vectors },
    .{ "SIMPLE-VECTOR", bit(.simple_vec) },
    .{ "STRING", strings },
    .{ "SIMPLE-STRING", bit(.simple_text) },
    .{ "SEQUENCE", list | vectors },
    .{ "FUNCTION", bit(.function) | bit(.generic) },
    .{ "COMPILED-FUNCTION", bit(.function) | bit(.generic) },
    .{ "GENERIC-FUNCTION", bit(.generic) },
    .{ "STANDARD-GENERIC-FUNCTION", bit(.generic) },
    .{ "METHOD", bit(.method) },
    .{ "STANDARD-METHOD", bit(.method) },
    .{ "CLASS", classes },
    .{ "STANDARD-CLASS", bit(.standard_class) },
    .{ "BUILT-IN-CLASS", bit(.builtin_class) },
    .{ "STRUCTURE-CLASS", bit(.structure_class) },
    .{ "STANDARD-OBJECT", classes | bit(.instance) | bit(.method) | bit(.generic) },
    .{ "HASH-TABLE", bit(.hash) },
    .{ "PACKAGE", bit(.package) },
    .{ "PATHNAME", bit(.pathname) },
    .{ "READTABLE", bit(.readtable) },
    .{ "STREAM", bit(.file) | bit(.string_stream) | bit(.broadcast) | bit(.synonym) | bit(.two_way) | bit(.pretty) },
    .{ "FILE-STREAM", bit(.file) },
    .{ "STRING-STREAM", bit(.string_stream) },
    .{ "BROADCAST-STREAM", bit(.broadcast) },
    .{ "SYNONYM-STREAM", bit(.synonym) },
    .{ "TWO-WAY-STREAM", bit(.two_way) },
});

const Id = i16;
const Pair = struct { a: Id, b: Id };
const Class = struct { object: Value, cpl: Value };
const Shape = struct { rank: ?i64 = null, dims: Value = nil };
const Bound = struct { value: Value = nil, open: bool = false };
const Range = struct { lo: Bound = .{}, hi: Bound = .{} };
const Node = struct {
    spec: Value,
    mask: Mask = all,
    data: union(enum) {
        plain,
        intersection: Pair,
        product: Pair,
        eql: Value,
        range: Range,
        shape: Shape,
        class: Class,
        predicate: Value,
        unresolved: Value,
    } = .plain,
};

const Term = struct { id: Id, next: ?*const Term = null };
const eq = struct {
    fn f(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
}.f;

const Query = struct {
    th: *Thread,
    // 展開結果も GC が走査するスタックに置く。節点は 1 から数える。
    nodes: [384]Node = undefined,
    count: usize = 0,
    fuel: usize = 8192,
    depth: usize = 0,
    // COMPLEX の引数の妥当性は、拡張前の実部と虚部の組で検査する。
    component: bool = false,

    fn universe(q: *Query) Mask {
        return if (q.component) all & ~(bit(.complex_single) | bit(.complex_double)) else all & ~empty_vectors;
    }

    fn tick(q: *Query) Fail!void {
        if (q.fuel == 0 or !q.th.stackOk()) return error.Limit;
        q.fuel -= 1;
    }

    fn put(q: *Query, n: Node) Fail!Id {
        if (q.count == q.nodes.len) return error.Limit;
        q.nodes[q.count] = n;
        q.count += 1;
        return @intCast(q.count);
    }

    fn node(q: *Query, id: Id) *const Node {
        return &q.nodes[@abs(id) - 1];
    }

    fn join(q: *Query, a: Id, b: Id, union_: bool) Fail!Id {
        const sign: Id = if (union_) -1 else 1;
        return sign * try q.put(.{ .spec = nil, .data = .{ .intersection = .{ .a = sign * a, .b = sign * b } } });
    }

    fn sys(q: *Query, name: []const u8, arg: Value) Fail!Value {
        const rt = q.th.rt;
        const sym = (rt.findSymbol(rt.sys, name) orelse return error.Limit).symbol;
        const r = try checked(q.th.call(rt.symbolPtr(sym).function, &.{arg}));
        q.th.mv_count = 1;
        return r;
    }

    fn classType(q: *Query, spec: Value, desc: Value) Fail!Id {
        const d = Runtime.vectorPtr(desc).items();
        const rt = q.th.rt;
        if (d.len >= 16 and d[0] != rt.findSymbol(rt.cl, "STANDARD-OBJECT").?.symbol) {
            const c = d[9];
            const cpl = Runtime.vectorPtr(clos.class(c).descriptor).items()[12];
            if (cpl == nil) return q.put(.{ .spec = spec, .data = .{ .unresolved = c } });
            return q.put(.{ .spec = spec, .mask = bit(.instance), .data = .{ .class = .{ .object = c, .cpl = cpl } } });
        }
        if (d[0] == rt.findSymbol(rt.cl, "RANDOM-STATE").?.symbol) return q.put(.{ .spec = spec, .mask = bit(.random_state) });
        if (d[0] == rt.findSymbol(rt.cl, "STRUCTURE-OBJECT").?.symbol) return q.put(.{ .spec = spec, .mask = bit(.structure) | bit(.random_state) });
        const c = try q.sys("%DESCRIPTION-CLASS", desc);
        const kind: Kind = switch (clos.class(c).header.aux) {
            2 => if (d[0] == rt.findSymbol(rt.cl, "RESTART").?.symbol) .restart else .structure,
            3 => .condition,
            else => return q.parse(d[0]),
        };
        const cpl = try q.sys("%CLASS-CPL-OBJECTS", c);
        return q.put(.{ .spec = spec, .mask = bit(kind), .data = .{ .class = .{ .object = c, .cpl = cpl } } });
    }

    fn singleton(q: *Query, v: Value) Fail!Id {
        if (v == nil or v == q.th.rt.t) {
            const sym = if (v == nil) q.th.rt.syms.null else q.th.rt.t;
            return q.put(.{ .spec = sym, .mask = if (v == nil) bit(.null_value) else bit(.truth), .data = .{ .eql = v } });
        }
        if (types.isInteger(v)) return q.put(.{ .spec = nil, .mask = int, .data = .{ .range = .{ .lo = .{ .value = v }, .hi = .{ .value = v } } } });
        return q.put(.{ .spec = nil, .data = .{ .eql = v } });
    }

    fn parse(q: *Query, raw: Value) Fail!Id {
        try q.tick();
        if (q.depth >= 96 or q.count == q.nodes.len) return error.Limit;
        q.depth += 1;
        defer q.depth -= 1;
        const th = q.th;
        const rt = th.rt;
        const spec = try types.typeExpand(th, raw);
        if (spec == nil or spec == rt.t) return q.put(.{ .spec = spec, .mask = if (spec == nil) 0 else all });
        if (Runtime.kindOf(spec) == .class) return q.classType(spec, clos.class(spec).descriptor);
        const head = if (spec.isCons()) car(spec) else spec;
        const args = if (spec.isCons()) cdr(spec) else nil;
        if (!Runtime.isSymbol(head) or head == nil or types.listLen(args) == null) return types.unknown(th, spec);
        if (!spec.isCons()) {
            if (types.classOf(rt, spec)) |d| return q.classType(spec, d);
            if (types.conditionClassName(rt, spec)) return q.put(.{ .spec = spec, .mask = bit(.condition_class) });
        }
        var buf: [64]u8 = undefined;
        const name = types.asciiName(rt, head, &buf) orelse "";
        if (rt.symbolPtr(head).package != rt.cl.obj) {
            if (!spec.isCons()) {
                if (types.ForeignType.fromSymbol(rt, spec)) |t| return q.put(.{ .spec = spec, .mask = switch (t) {
                    .pointer => bit(.foreign_pointer),
                    .memory => bit(.foreign_memory),
                } });
            }
            if (types.classOf(rt, head) != null) return types.unknown(th, spec);
            return q.put(.{ .spec = spec, .data = .{ .unresolved = spec } });
        }
        const expanded = if (spec.isCons()) try types.resultType(th, spec) else spec;
        if (expanded != spec) return q.parse(expanded);
        // component では completeType が入れ子の COMPLEX も検査済み。
        // 同じ引数の妥当性を再び問い合わせると入れ子ごとに探索が倍増する。
        if (!(q.component and eq(name, "COMPLEX"))) switch (types.validate(th, spec)) {
            .invalid => {
                if (types.knownTypeName(name) or types.classOf(rt, head) != null) return types.unknown(th, spec);
                return q.put(.{ .spec = spec, .data = .{ .unresolved = spec } });
            },
            .unimplemented => return q.put(.{ .spec = spec, .data = .{ .unresolved = spec } }),
            .ok => {},
        };
        const first = if (args.isCons()) car(args) else Value.unbound;
        const second = if (args.isCons() and cdr(args).isCons()) car(cdr(args)) else Value.unbound;
        if (eq(name, "NOT")) return -try q.parse(first);
        const member = eq(name, "MEMBER") or eq(name, "EQL");
        if (member or eq(name, "OR") or eq(name, "AND")) {
            const union_ = !eq(name, "AND");
            var x = args;
            var id = try q.parse(if (union_) nil else rt.t);
            while (x.isCons()) : (x = cdr(x)) {
                const part = if (member) try q.singleton(car(x)) else try q.parse(car(x));
                id = try q.join(id, part, union_);
            }
            return id;
        }
        if (eq(name, "SATISFIES")) {
            if (q.builtin(first, numbers.realp)) return q.parse(rt.syms.real);
            return q.put(.{ .spec = spec, .data = .{ .predicate = first } });
        }
        var mask = names.get(name) orelse return types.unknown(th, spec);
        if (!q.component and eq(name, "COMPLEX")) {
            if (q.wild(first)) return q.put(.{ .spec = spec, .mask = complexes });
            const part = try types.upgradePart(th, first);
            const m: Mask = if (part == rt.syms.real) complexes else if (part == rt.findSymbol(rt.cl, "RATIONAL").?.symbol)
                bit(.complex)
            else if (part == rt.findSymbol(rt.cl, "SINGLE-FLOAT").?.symbol)
                bit(.complex_single)
            else if (part == rt.findSymbol(rt.cl, "DOUBLE-FLOAT").?.symbol)
                bit(.complex_double)
            else if (part == rt.findSymbol(rt.cl, "FLOAT").?.symbol)
                bit(.complex_single) | bit(.complex_double)
            else if (part.isCons() and car(part) == rt.findSymbol(rt.cl, "OR").?.symbol)
                bit(.complex) | (if (car(cdr(part)) == rt.findSymbol(rt.cl, "SINGLE-FLOAT").?.symbol) bit(.complex_single) else bit(.complex_double))
            else
                0;
            return q.put(.{ .spec = spec, .mask = m });
        }
        if (q.component) {
            if (eq(name, "NUMBER")) return q.put(.{ .spec = spec, .mask = real | bit(.complex) });
            if (eq(name, "COMPLEX")) {
                if (q.wild(first)) return q.put(.{ .spec = spec, .mask = bit(.complex) });
                // 有理数の虚部が 0 なら実数に正規化される。
                const part = try q.parse(first);
                const imag = try q.join(part, -try q.singleton(fix(0)), false);
                return q.put(.{ .spec = spec, .mask = bit(.complex), .data = .{ .product = .{ .a = part, .b = imag } } });
            }
            // 要素型 NIL のベクタは長さ 0 の場合だけ存在できる。
            if (mask & vectors == vectors) mask |= empty_vectors;
            if (mask == simple) mask |= bit(.simple_empty_vec);
        }
        if (eq(name, "CONS") and args != nil) {
            const a = try q.parse(if (q.wild(first)) rt.t else first);
            const b = try q.parse(if (q.wild(second)) rt.t else second);
            return q.put(.{ .spec = spec, .mask = mask, .data = .{ .product = .{ .a = a, .b = b } } });
        }
        if (mask != 0 and mask & ~real == 0) return q.numeric(spec, mask, name, first, second);
        if (mask != 0 and mask & ~(arrays | empty_vectors) == 0 and args != nil) return q.array(spec, mask, name, args, first, second);
        return q.put(.{ .spec = spec, .mask = mask });
    }

    fn builtin(q: *Query, symbol: Value, impl: function.Impl) bool {
        const f = q.th.rt.symbolPtr(symbol).function;
        return f.isFunctionPointer() and function.kindOfFunction(f) == .native_function and function.nativePtr(f).implFn() == impl;
    }

    fn wild(q: *Query, x: Value) bool {
        return x == Value.unbound or types.isStar(q.th, x);
    }

    fn bound(q: *Query, x: Value) Bound {
        if (q.wild(x)) return .{};
        return if (x.isCons()) .{ .value = car(x), .open = true } else .{ .value = x };
    }

    fn numeric(q: *Query, spec: Value, mask: Mask, name: []const u8, a: Value, b: Value) Fail!Id {
        var r = Range{};
        if (eq(name, "BIGNUM")) return q.join(try q.parse(q.th.rt.syms.integer), -try q.parse(q.th.rt.findSymbol(q.th.rt.cl, "FIXNUM").?.symbol), false);
        if (eq(name, "FIXNUM")) {
            r.lo.value = fix(values.most_negative_fixnum);
            r.hi.value = fix(values.most_positive_fixnum);
        } else if (eq(name, "BIT") or eq(name, "MOD")) {
            r.lo.value = fix(0);
            r.hi = .{ .value = if (a == Value.unbound) fix(2) else a, .open = true };
        } else if (eq(name, "SIGNED-BYTE") or eq(name, "UNSIGNED-BYTE")) {
            const signed = eq(name, "SIGNED-BYTE");
            if (!signed) r.lo.value = fix(0);
            if (!q.wild(a)) {
                if (!a.isFixnum() or a.asFixnum() > 4096) return error.Limit;
                const n = try checked(numbers.ash(q.th, &.{ fix(1), fix(a.asFixnum() - @as(i64, @intFromBool(signed))) }));
                if (signed) r.lo.value = try checked(numbers.sub2(q.th, fix(0), n));
                r.hi = .{ .value = n, .open = true };
            }
        } else {
            r = .{ .lo = q.bound(a), .hi = q.bound(b) };
        }
        if (r.lo.value == nil and r.hi.value == nil) return q.put(.{ .spec = spec, .mask = mask });
        return q.put(.{ .spec = spec, .mask = mask, .data = .{ .range = r } });
    }

    fn array(q: *Query, spec: Value, initial: Mask, name: []const u8, args: Value, a: Value, b: Value) Fail!Id {
        var mask = initial;
        const vector = initial & ~(vectors | empty_vectors) == 0;
        const element = !vector or eq(name, "VECTOR");
        if (element and !q.wild(a)) {
            if (a == q.th.rt.t) {
                mask &= ~(characters | empty_vectors);
            } else if (q.component and a == nil) {
                mask &= empty_vectors;
            } else if (a == q.th.rt.findSymbol(q.th.rt.cl, "CHARACTER").?.symbol) {
                mask &= characters;
            } else if (a == q.th.rt.findSymbol(q.th.rt.cl, "BASE-CHAR").?.symbol) {
                mask = 0;
            } else return q.put(.{ .spec = spec, .mask = mask, .data = .{ .unresolved = spec } });
        }
        var shape = Shape{};
        if (vector) {
            if (!q.wild(if (element) b else a)) shape.dims = if (element) cdr(args) else args;
        } else if (!q.wild(b)) {
            shape.rank = if (b.isFixnum()) b.asFixnum() else @intCast(types.listLen(b).?);
            if (!b.isFixnum()) shape.dims = b;
            mask &= if (shape.rank == 1) vectors | empty_vectors else ~(vectors | empty_vectors);
        }
        if (shape.rank == null and shape.dims == nil) return q.put(.{ .spec = spec, .mask = mask });
        return q.put(.{ .spec = spec, .mask = mask, .data = .{ .shape = shape } });
    }

    // ¬(A ∩ B) のときだけ分岐する。葉の適用範囲をマスクで絞る。
    fn solve(q: *Query, todo: ?*const Term, done: ?*const Term, mask: Mask) Fail!Result {
        if (mask == 0) return .no;
        try q.tick();
        const t = todo orelse return q.leaves(done, mask);
        const n = q.node(t.id);
        if (n.data == .intersection) {
            const p = n.data.intersection;
            if (t.id > 0) return q.solve(&.{ .id = p.a, .next = &.{ .id = p.b, .next = t.next } }, done, mask);
            const a = try q.solve(&.{ .id = -p.a, .next = t.next }, done, mask);
            if (a == .yes) return a;
            return either(a, try q.solve(&.{ .id = -p.b, .next = t.next }, done, mask));
        }
        const exact = n.data == .plain or (n.data == .eql and n.mask != all);
        const allowed = if (t.id > 0) n.mask else if (exact) ~n.mask else all;
        return q.solve(t.next, &.{ .id = t.id, .next = done }, mask & allowed);
    }

    fn matches(q: *Query, id: Id, v: Value) Fail!Result {
        try q.tick();
        const n = q.node(id);
        const yes = switch (n.data) {
            .unresolved, .predicate => return .unknown,
            .eql => |x| lists.eql2(x, v),
            .intersection, .product => |p| blk: {
                const pair = n.data == .product;
                if (pair and !v.isCons()) break :blk false;
                const a = try q.matches(p.a, if (pair) car(v) else v);
                const b = try q.matches(p.b, if (pair) cdr(v) else v);
                break :blk switch (both(a, b)) {
                    .yes => true,
                    .no => false,
                    .unknown => return .unknown,
                };
            },
            .range => |r| if (n.spec == nil) lists.eql2(r.lo.value, v) else try types.typep(q.th, v, n.spec),
            else => try types.typep(q.th, v, n.spec),
        };
        return if (yes == (id > 0)) .yes else .no;
    }

    fn leaves(q: *Query, terms: ?*const Term, mask: Mask) Fail!Result {
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.data == .eql and p.id > 0) {
                var r: Result = .yes;
                var u = terms;
                while (u) |s| : (u = s.next) r = both(r, try q.matches(s.id, n.data.eql));
                return r;
            }
        }
        var result: Result = .no;
        var bits = mask;
        while (bits != 0) : (bits &= bits - 1) {
            const k: Kind = @fromBackingInt(@intCast(@ctz(bits)));
            result = either(result, try q.domain(terms, k));
            if (result == .yes) break;
        }
        return result;
    }

    fn domain(q: *Query, terms: ?*const Term, k: Kind) Fail!Result {
        try q.tick();
        var certain: Result = if (k == .other) .unknown else .yes;
        var parity: ?bool = null;
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.mask & bit(k) == 0) continue;
            switch (n.data) {
                .unresolved, .predicate => |key| {
                    var u = p.next;
                    while (u) |s| : (u = s.next) {
                        const m = q.node(s.id);
                        if ((p.id > 0) == (s.id > 0)) continue;
                        if (n.data == .predicate and m.data == .predicate and key == m.data.predicate) return .no;
                        if (n.data == .unresolved and m.data == .unresolved and key == m.data.unresolved) return .no;
                    }
                    if (k == .integer and n.data == .predicate and q.builtin(key, numbers.evenp)) {
                        parity = p.id > 0;
                    } else certain = .unknown;
                },
                // 整数は区間、NIL と T は専用の種類。ほかの有限個の除外は、
                // 残りが無限と分かる場合にだけ無視できる。
                .eql => |x| {
                    if (x.isCons() and k == .pair) certain = .unknown;
                    if (x.isChar() and bit(k) & (base | bit(.extended)) != 0) certain = .unknown;
                    if (numbers.isNumber(x) and bit(k) & real != 0) certain = .unknown;
                },
                else => {},
            }
        }
        const r = if (bit(k) & real != 0)
            try q.ranges(terms, k, .{}, parity)
        else if (k == .pair or k == .complex)
            try q.products(terms, null, null, k)
        else if (bit(k) & (arrays | empty_vectors) != 0)
            try q.shapes(terms, k)
        else if (bit(k) & (bit(.instance) | bit(.condition) | bit(.structure) | bit(.restart)) != 0)
            try q.classSet(terms, k)
        else
            Result.yes;
        return both(certain, r);
    }

    fn products(q: *Query, terms: ?*const Term, left: ?*const Term, right: ?*const Term, k: Kind) Fail!Result {
        try q.tick();
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.data != .product or n.mask != bit(k)) continue;
            const pair = n.data.product;
            if (p.id > 0) return q.products(p.next, &.{ .id = pair.a, .next = left }, &.{ .id = pair.b, .next = right }, k);
            const a = try q.products(p.next, &.{ .id = -pair.a, .next = left }, right, k);
            if (a == .yes) return a;
            return either(a, try q.products(p.next, left, &.{ .id = -pair.b, .next = right }, k));
        }
        const domain_mask = if (k == .complex) real else q.universe();
        const a = try q.solve(left, null, domain_mask);
        if (a == .no) return .no;
        return both(a, try q.solve(right, null, domain_mask));
    }

    fn accepts(q: *Query, terms: ?*const Term, k: Kind, cpl: Value) bool {
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.data == .class and n.mask == bit(k) and contains(cpl, n.data.class.object) != (p.id > 0)) return false;
        }
        return true;
    }

    fn classSet(q: *Query, terms: ?*const Term, k: Kind) Fail!Result {
        var positive = false;
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.data != .class or n.mask != bit(k)) continue;
            const c = n.data.class;
            if (p.id < 0) {
                const rt = q.th.rt;
                const root = switch (k) {
                    .condition => "CONDITION",
                    .structure => "STRUCTURE-OBJECT",
                    .restart => "RESTART",
                    else => continue,
                };
                if (types.classOf(rt, rt.findSymbol(rt.cl, root).?.symbol) == clos.class(c.object).descriptor) return .no;
                continue;
            }
            positive = true;
            if (q.accepts(terms, k, c.cpl)) return .yes;
            var u = terms;
            while (u) |s| : (u = s.next) {
                const m = q.node(s.id);
                if (s.id < 0 and m.data == .class and contains(c.cpl, m.data.class.object)) return .no;
            }
        }
        if (!positive) return if (k == .instance) .unknown else .yes;
        // 多重継承の交わりは、実在する下位クラスの CPL で反例を確認する。
        if (k == .instance) {
            const rt = q.th.rt;
            var cs = rt.symbolPtr(rt.findSymbol(rt.sys, "*STANDARD-CLASSES*").?.symbol).value;
            while (cs.isCons()) : (cs = cdr(cs)) {
                try q.tick();
                const d = Runtime.vectorPtr(clos.class(car(cs)).descriptor).items();
                if (d.len >= 16 and d[12] != nil and q.accepts(terms, k, d[12])) return .yes;
            }
        }
        return .unknown;
    }

    fn shapes(q: *Query, terms: ?*const Term, k: Kind) Fail!Result {
        var rank: ?i64 = if (bit(k) & (vectors | empty_vectors) != 0) 1 else null;
        var dims: [64]?i64 = @splat(null);
        if (bit(k) & empty_vectors != 0) dims[0] = 0;
        var result: Result = .yes;
        // 等式をまとめ、負の指定がそのすべてを覆うか確かめる。
        for ([_]bool{ true, false }) |positive| {
            var t = terms;
            while (t) |p| : (t = p.next) {
                const n = q.node(p.id);
                if (n.data != .shape or n.mask & bit(k) == 0 or (p.id > 0) != positive) continue;
                const s = n.data.shape;
                var covers = true;
                if (s.rank) |r| {
                    if (rank != null and rank != r) {
                        if (positive) return .no;
                        continue;
                    }
                    if (positive) rank = r;
                    if (rank == null) covers = false;
                }
                var x = s.dims;
                var i: usize = 0;
                while (x.isCons()) : (x = cdr(x)) {
                    if (i >= dims.len) return error.Limit;
                    if (!q.wild(car(x))) {
                        const d = car(x).asFixnum();
                        if (positive) {
                            if (dims[i] != null and dims[i] != d) return .no;
                            dims[i] = d;
                        } else if (dims[i] != d) covers = false;
                    }
                    i += 1;
                }
                if (!positive and covers) return .no;
            }
        }
        if ((rank orelse 0) > dims.len) result = .unknown;
        var size: u64 = 1;
        for (dims) |d| size *|= @intCast(d orelse 1);
        if (size > std.math.maxInt(u32)) result = .unknown;
        return result;
    }

    fn cmp(q: *Query, comptime op: numbers.Cmp, a: Value, b: Value) Fail!bool {
        return try checked(numbers.compare2(q.th, op, a, b)) != nil;
    }

    fn tighter(q: *Query, a: Bound, b: Bound, lower: bool) Fail!Bound {
        if (a.value == nil) return b;
        if (b.value == nil) return a;
        if (try q.cmp(.eq, a.value, b.value)) return if (a.open) a else b;
        return if (try q.cmp(.gt, a.value, b.value) == lower) a else b;
    }

    fn ranges(q: *Query, terms: ?*const Term, k: Kind, initial: Range, parity: ?bool) Fail!Result {
        try q.tick();
        var r = initial;
        var t = terms;
        while (t) |p| : (t = p.next) {
            const n = q.node(p.id);
            if (n.data != .range or n.mask & bit(k) == 0) continue;
            const s = n.data.range;
            if (p.id > 0) {
                r.lo = try q.tighter(r.lo, s.lo, true);
                r.hi = try q.tighter(r.hi, s.hi, false);
            } else {
                var a: Result = .no;
                if (s.lo.value != nil) {
                    const hi = try q.tighter(r.hi, .{ .value = s.lo.value, .open = !s.lo.open }, false);
                    a = try q.ranges(p.next, k, .{ .lo = r.lo, .hi = hi }, parity);
                }
                if (a == .yes or s.hi.value == nil) return a;
                const lo = try q.tighter(r.lo, .{ .value = s.hi.value, .open = !s.hi.open }, true);
                return either(a, try q.ranges(p.next, k, .{ .lo = lo, .hi = r.hi }, parity));
            }
        }
        const lo = r.lo.value;
        const hi = r.hi.value;
        if (lo != nil and hi != nil) {
            if (try q.cmp(.gt, lo, hi)) return .no;
            if (try q.cmp(.eq, lo, hi)) {
                if (r.lo.open or r.hi.open) return .no;
                if (k == .ratio) {
                    const exact = try checked(numbers.rational(q.th, &.{lo}));
                    return if (types.isInteger(exact)) .no else .yes;
                }
            }
        }
        switch (k) {
            .integer => {
                if (lo == nil or hi == nil) return .yes;
                var x = try checked(numbers.ceiling(q.th, &.{lo}));
                q.th.mv_count = 1;
                if (r.lo.open and try q.cmp(.eq, lo, x)) x = try checked(numbers.add2(q.th, x, fix(1)));
                if (parity) |even| {
                    if ((try checked(numbers.evenp(q.th, &.{x})) != nil) != even) x = try checked(numbers.add2(q.th, x, fix(1)));
                }
                return if (try q.inside(x, r)) .yes else .no;
            },
            .ratio => return .yes,
            .single => return q.floatWitness(f32, r),
            .double => return q.floatWitness(f64, r),
            else => unreachable,
        }
    }

    fn inside(q: *Query, x: Value, r: Range) Fail!bool {
        if (r.lo.value != nil and !(if (r.lo.open) try q.cmp(.gt, x, r.lo.value) else try q.cmp(.ge, x, r.lo.value))) return false;
        if (r.hi.value != nil and !(if (r.hi.open) try q.cmp(.lt, x, r.hi.value) else try q.cmp(.le, x, r.hi.value))) return false;
        return true;
    }

    // 丸めた境界だけでは包含を断定できない。隣接する浮動小数を元の境界と比較する。
    fn floatWitness(q: *Query, comptime F: type, r: Range) Fail!Result {
        const lower = r.lo.value != nil;
        const edge = if (lower) r.lo.value else r.hi.value;
        if (edge == nil) return .yes;
        const f: F = @floatCast(numbers.hashF64(q.th, edge) orelse return error.Lisp);
        if (!std.math.isFinite(f)) return .unknown;
        const next = std.math.nextAfter(F, f, if (lower) std.math.inf(F) else -std.math.inf(F));
        var exact = false;
        for ([_]F{ f, next }, 0..) |v, i| {
            if (!std.math.isFinite(v)) return .unknown;
            const x = if (F == f32) Value.fromSingle(v) else q.th.rt.makeDouble(v) catch {
                _ = q.th.outOfMemory();
                return error.Lisp;
            };
            if (i == 0) exact = try q.cmp(.eq, edge, x);
            if (try q.inside(x, r)) return .yes;
        }
        return if (exact) .no else .unknown;
    }
};

fn difference(th: *Thread, a: Value, b: Value, component: bool) Fail!Result {
    var q = Query{ .th = th, .component = component };
    const left = try q.parse(a);
    const right = try q.parse(b);
    return q.solve(&.{ .id = left, .next = &.{ .id = -right } }, null, q.universe());
}

pub fn subtype(th: *Thread, a: Value, b: Value, component: bool) types.Fail!Result {
    const r = difference(th, a, b, component) catch |err| switch (err) {
        error.Limit => return .unknown,
        error.Lisp => return error.Lisp,
    };
    return switch (r) {
        .no => .yes,
        .yes => .no,
        .unknown => .unknown,
    };
}

pub fn subtypepFn(th: *Thread, args: []const Value) Value {
    const result = subtype(th, args[0], args[1], false) catch return Value.unwind;
    th.mv[1] = th.rt.boolean(result != .unknown);
    th.mv_count = 2;
    return th.rt.boolean(result == .yes);
}

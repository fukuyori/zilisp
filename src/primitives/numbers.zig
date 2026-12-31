//! 数の演算（詳細設計 §2.2・§2.4。Phase 20 で数の階層を実装）。
//!
//! 数の種類：fixnum（62 ビット）、bignum（limb 列。src/values/object.zig）、比（約分済み、分母は 2 以上）、
//! single-float、double-float・複素数。
//! 規則（CLHS 12.1.4）：
//!   - 整数と比どうしの演算は正確（結果の比は約分し、分母が 1 なら整数、整数は収まれば fixnum）
//!   - 浮動小数が混ざれば浮動小数（double-float が混ざれば double-float、そうでなければ single-float）
//!   - 比較は正確（浮動小数を有理数とみなす。CLHS 12.1.4.1.1）
//! 多倍長の演算は std.math.big.int を使う。途中の値は Zig のヒープ（gpa）に置き、結果だけを Lisp のヒープに作る。

const std = @import("std");
const big = std.math.big.int;
const Managed = big.Managed;
const Value = @import("../values/value.zig").Value;
const Thread = @import("../runtime/thread.zig").Thread;
const Runtime = @import("../runtime/runtime.zig").Runtime;

pub const Num = union(enum) {
    fix: i64,
    big: Value,
    ratio: Value,
    single: f32,
    double: f64,
};

pub fn toNum(v: Value) ?Num {
    if (v.isFixnum()) return .{ .fix = v.asFixnum() };
    if (v.isSingleFloat()) return .{ .single = v.asSingle() };
    if (v.isOther()) switch (Runtime.kindOf(v).?) {
        .double_float => return .{ .double = Runtime.doubleValue(v) },
        .bignum => return .{ .big = v },
        .ratio => return .{ .ratio = v },
        else => {},
    };
    return null;
}

pub fn isNumber(v: Value) bool {
    return toNum(v) != null or Runtime.kindOf(v) == .complex;
}

fn isInteger(n: Num) bool {
    return n == .fix or n == .big;
}

fn isExact(n: Num) bool {
    return n == .fix or n == .big or n == .ratio;
}

fn cl(th: *Thread, name: []const u8) Value {
    return (th.rt.findSymbol(th.rt.cl, name) orelse unreachable).symbol;
}

// ---------------------------------------------------------------------------
// エラー

fn divisionByZero(th: *Thread) Value {
    return th.signal(.division_by_zero, "0 で割りました", Value.unbound, Value.unbound);
}

/// 0 除算。演算（SBCL 2.6.7 の arithmetic-error-operation の名前）と被演算子を、expected に (演算 被演算子…) で渡す
/// （condition の :operation と :operands になる。トップレベルの報告には書かない）
fn divisionByZeroOp(th: *Thread, op: []const u8, a: Value, b: Value) Value {
    const rt = th.rt;
    const opsym = (rt.findSymbol(rt.cl, op) orelse unreachable).symbol;
    const tail = rt.cons(b, Value.nil) catch return th.outOfMemory();
    const mid = rt.cons(a, tail) catch return th.outOfMemory();
    const form = rt.cons(opsym, mid) catch return th.outOfMemory();
    return th.signal(.division_by_zero, "0 で割りました", Value.unbound, form);
}

fn numArg(th: *Thread, v: Value) ?Num {
    if (toNum(v)) |n| return n;
    _ = th.typeError(v, th.rt.syms.number);
    return null;
}

/// 実数
fn realArg(th: *Thread, v: Value) ?Num {
    if (toNum(v)) |n| return n;
    _ = th.typeError(v, th.rt.syms.real);
    return null;
}

fn integerArg(th: *Thread, v: Value) ?Num {
    if (toNum(v)) |n| if (isInteger(n)) return n;
    _ = th.typeError(v, th.rt.syms.integer);
    return null;
}

fn rationalArg(th: *Thread, v: Value) ?Num {
    if (toNum(v)) |n| if (isExact(n)) return n;
    _ = th.typeError(v, cl(th, "RATIONAL"));
    return null;
}

// ---------------------------------------------------------------------------
// 浮動小数を作る（溢れ・NaN はエラー）

fn single(th: *Thread, f: f32) Value {
    if (std.math.isNan(f)) return th.signal(.floating_point_invalid_operation, "浮動小数の不正な演算です", Value.unbound, Value.unbound);
    if (std.math.isInf(f)) return th.signal(.floating_point_overflow, "浮動小数の演算が溢れました", Value.unbound, Value.unbound);
    return Value.fromSingle(f);
}

fn double(th: *Thread, f: f64) Value {
    if (std.math.isNan(f)) return th.signal(.floating_point_invalid_operation, "浮動小数の不正な演算です", Value.unbound, Value.unbound);
    if (std.math.isInf(f)) return th.signal(.floating_point_overflow, "浮動小数の演算が溢れました", Value.unbound, Value.unbound);
    return th.rt.makeDouble(f) catch th.outOfMemory();
}

// ---------------------------------------------------------------------------
// 整数（fixnum・bignum の Value）の演算

/// 整数の値を big.Const にする（fixnum は buf に置く。bignum の limb は、GC が起こり得る処理をまたいで使わないこと）
fn intConst(v: Value, buf: *[2]usize) big.Const {
    if (v.isFixnum()) return big.Mutable.init(buf, v.asFixnum()).toConst();
    return Runtime.bignumConst(v);
}

pub fn fromI128(th: *Thread, x: i128) Value {
    if (x >= std.math.minInt(i64) and x <= std.math.maxInt(i64)) {
        const i: i64 = @intCast(x);
        if (Value.fixnumFits(i)) return Value.fromFixnum(i);
    }
    var m = Managed.initSet(th.rt.gpa, x) catch return th.outOfMemory();
    defer m.deinit();
    return th.rt.makeInteger(m.toConst()) catch th.outOfMemory();
}

/// Managed の値を整数の Value にして、Managed を解放する
fn finish(th: *Thread, m: *Managed) Value {
    defer m.deinit();
    return th.rt.makeInteger(m.toConst()) catch th.outOfMemory();
}

fn toManaged(th: *Thread, v: Value) ?Managed {
    var buf: [2]usize = undefined;
    const m = intConst(v, &buf).toManaged(th.rt.gpa) catch {
        _ = th.outOfMemory();
        return null;
    };
    return m;
}

const IntOp = enum { add, sub, mul };

fn intArith(th: *Thread, comptime op: IntOp, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) {
        const x: i128 = a.asFixnum();
        const y: i128 = b.asFixnum();
        return fromI128(th, switch (op) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
        });
    }
    var x = toManaged(th, a) orelse return Value.unwind;
    defer x.deinit();
    var y = toManaged(th, b) orelse return Value.unwind;
    defer y.deinit();
    var r = Managed.init(th.rt.gpa) catch return th.outOfMemory();
    (switch (op) {
        .add => r.add(&x, &y),
        .sub => r.sub(&x, &y),
        .mul => r.mul(&x, &y),
    }) catch {
        r.deinit();
        return th.outOfMemory();
    };
    return finish(th, &r);
}

fn intNeg(th: *Thread, a: Value) Value {
    return intArith(th, .sub, Value.fromFixnum(0), a);
}

fn intOrder(a: Value, b: Value) std.math.Order {
    if (a.isFixnum() and b.isFixnum()) return std.math.order(a.asFixnum(), b.asFixnum());
    var ba: [2]usize = undefined;
    var bb: [2]usize = undefined;
    return intConst(a, &ba).order(intConst(b, &bb));
}

fn intSign(a: Value) i2 {
    if (a.isFixnum()) {
        const i = a.asFixnum();
        return if (i > 0) 1 else if (i < 0) -1 else 0;
    }
    return if (Runtime.bignumPtr(a).positive()) 1 else -1;
}

fn intIsOdd(a: Value) bool {
    if (a.isFixnum()) return @mod(a.asFixnum(), 2) != 0;
    return Runtime.bignumConst(a).isOdd();
}

const DivMode = enum { floor, ceiling, truncate, round };

const QR = struct { q: Value, r: Value };

/// 整数の割り算（b は 0 でないこと）。q は整数、r = a - q*b
fn intDivMod(th: *Thread, a: Value, b: Value, mode: DivMode) ?QR {
    if (a.isFixnum() and b.isFixnum()) {
        const x = a.asFixnum();
        const y = b.asFixnum();
        var q: i64 = undefined;
        var r: i64 = undefined;
        switch (mode) {
            .truncate => {
                q = @divTrunc(x, y);
                r = @rem(x, y);
            },
            else => {
                q = @divFloor(x, y);
                r = @mod(x, y);
                if (mode == .ceiling and r != 0) {
                    q += 1;
                    r -= y;
                } else if (mode == .round and r != 0) {
                    // 2r と y を比べ、半分なら偶数へ（y > 0 なら 0 ≦ r < y、y < 0 なら y < r ≦ 0）
                    const twice: i128 = @as(i128, r) * 2;
                    const c = std.math.order(twice, @as(i128, y));
                    const up = if (y > 0) (c == .gt or (c == .eq and @mod(q, 2) != 0)) else (c == .lt or (c == .eq and @mod(q, 2) != 0));
                    if (up) {
                        q += 1;
                        r -= y;
                    }
                }
            },
        }
        const qv = fromI128(th, q);
        if (qv == Value.unwind) return null;
        return .{ .q = qv, .r = Value.fromFixnum(r) };
    }
    var x = toManaged(th, a) orelse return null;
    defer x.deinit();
    var y = toManaged(th, b) orelse return null;
    defer y.deinit();
    var q = Managed.init(th.rt.gpa) catch {
        _ = th.outOfMemory();
        return null;
    };
    var r = Managed.init(th.rt.gpa) catch {
        q.deinit();
        _ = th.outOfMemory();
        return null;
    };
    (if (mode == .truncate) q.divTrunc(&r, &x, &y) else q.divFloor(&r, &x, &y)) catch {
        q.deinit();
        r.deinit();
        _ = th.outOfMemory();
        return null;
    };
    var qv = finish(th, &q);
    if (qv == Value.unwind) {
        r.deinit();
        return null;
    }
    var rv = finish(th, &r);
    if (rv == Value.unwind) return null;
    if ((mode == .ceiling or mode == .round) and intSign(rv) != 0) {
        var up = mode == .ceiling;
        if (mode == .round) {
            const twice = intArith(th, .add, rv, rv);
            if (twice == Value.unwind) return null;
            const c = intOrder(twice, b);
            up = if (intSign(b) > 0) (c == .gt or (c == .eq and intIsOdd(qv))) else (c == .lt or (c == .eq and intIsOdd(qv)));
        }
        if (up) {
            qv = intArith(th, .add, qv, Value.fromFixnum(1));
            if (qv == Value.unwind) return null;
            rv = intArith(th, .sub, rv, b);
            if (rv == Value.unwind) return null;
        }
    }
    return .{ .q = qv, .r = rv };
}

fn intGcd(th: *Thread, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) {
        // 絶対値は fixnum に収まらないことがある（most-negative-fixnum。Codex のレビュー P20 #1）
        const x: u64 = @abs(a.asFixnum());
        const y: u64 = @abs(b.asFixnum());
        if (x == 0) return fromI128(th, y);
        if (y == 0) return fromI128(th, x);
        return fromI128(th, std.math.gcd(x, y));
    }
    var x = toManaged(th, a) orelse return Value.unwind;
    defer x.deinit();
    var y = toManaged(th, b) orelse return Value.unwind;
    defer y.deinit();
    x.abs();
    y.abs();
    if (x.eqlZero()) return th.rt.makeInteger(y.toConst()) catch th.outOfMemory();
    if (y.eqlZero()) return th.rt.makeInteger(x.toConst()) catch th.outOfMemory();
    var r = Managed.init(th.rt.gpa) catch return th.outOfMemory();
    r.gcd(&x, &y) catch {
        r.deinit();
        return th.outOfMemory();
    };
    return finish(th, &r);
}

/// 整数の値を浮動小数にする（最も近い値。表せなければ無限大）
fn intToFloat(comptime F: type, v: Value) F {
    if (v.isFixnum()) return @floatFromInt(v.asFixnum());
    return Runtime.bignumConst(v).toFloat(F, .nearest_even)[0];
}

fn bitLength(v: Value) usize {
    var buf: [2]usize = undefined;
    const c = intConst(v, &buf);
    return c.bitCountAbs();
}

// ---------------------------------------------------------------------------
// 有理数（整数と比）

const Parts = struct { num: Value, den: Value };

fn parts(v: Value) Parts {
    if (v.isOther() and Runtime.kindOf(v) == .ratio) {
        const r = Runtime.ratioPtr(v);
        return .{ .num = r.numerator, .den = r.denominator };
    }
    return .{ .num = v, .den = Value.fromFixnum(1) };
}

/// n/d を約分して有理数にする（d は 0 でないこと）
fn makeRational(th: *Thread, n0: Value, d0: Value) Value {
    var n = n0;
    var d = d0;
    if (intSign(d) < 0) {
        n = intNeg(th, n);
        if (n == Value.unwind) return n;
        d = intNeg(th, d);
        if (d == Value.unwind) return d;
    }
    const g = intGcd(th, n, d);
    if (g == Value.unwind) return g;
    if (!(g.isFixnum() and g.asFixnum() == 1)) {
        n = (intDivMod(th, n, g, .truncate) orelse return Value.unwind).q;
        d = (intDivMod(th, d, g, .truncate) orelse return Value.unwind).q;
    }
    if (d.isFixnum() and d.asFixnum() == 1) return n;
    return th.rt.makeRatioRaw(n, d) catch th.outOfMemory();
}

fn ratArith(th: *Thread, comptime op: enum { add, sub, mul, div }, a: Value, b: Value) Value {
    const x = parts(a);
    const y = parts(b);
    switch (op) {
        .add, .sub => {
            const p = intArith(th, .mul, x.num, y.den);
            if (p == Value.unwind) return p;
            const q = intArith(th, .mul, y.num, x.den);
            if (q == Value.unwind) return q;
            const n = intArith(th, if (op == .add) .add else .sub, p, q);
            if (n == Value.unwind) return n;
            const d = intArith(th, .mul, x.den, y.den);
            if (d == Value.unwind) return d;
            return makeRational(th, n, d);
        },
        .mul => {
            const n = intArith(th, .mul, x.num, y.num);
            if (n == Value.unwind) return n;
            const d = intArith(th, .mul, x.den, y.den);
            if (d == Value.unwind) return d;
            return makeRational(th, n, d);
        },
        .div => {
            if (intSign(y.num) == 0) return divisionByZero(th);
            const n = intArith(th, .mul, x.num, y.den);
            if (n == Value.unwind) return n;
            const d = intArith(th, .mul, x.den, y.num);
            if (d == Value.unwind) return d;
            return makeRational(th, n, d);
        },
    }
}

/// 有理数どうしの比較（分母は正なので、交差して掛けた値を比べる）
fn ratOrder(th: *Thread, a: Value, b: Value) ?std.math.Order {
    const x = parts(a);
    const y = parts(b);
    if (x.den.isFixnum() and x.den.asFixnum() == 1 and y.den.isFixnum() and y.den.asFixnum() == 1) return intOrder(x.num, y.num);
    const p = intArith(th, .mul, x.num, y.den);
    if (p == Value.unwind) return null;
    const q = intArith(th, .mul, y.num, x.den);
    if (q == Value.unwind) return null;
    return intOrder(p, q);
}

/// 有理数 n/d を浮動小数にする（最も近い値）。
/// 64 ビット以上の商を求め、余りがあれば最下位のビットを立てて（sticky）から丸めるので、丸めは1回で正しい
fn ratToFloat(comptime F: type, th: *Thread, n: Value, d: Value) ?F {
    const nb = bitLength(n);
    const db = bitLength(d);
    const mant_bits = std.math.floatMantissaBits(F) + 1;
    if (nb <= mant_bits and db <= mant_bits) return intToFloat(F, n) / intToFloat(F, d);
    const shift: isize = 66 + @as(isize, @intCast(db)) - @as(isize, @intCast(nb));
    var x = toManaged(th, n) orelse return null;
    defer x.deinit();
    var y = toManaged(th, d) orelse return null;
    defer y.deinit();
    const negative = !x.isPositive();
    x.abs();
    (if (shift >= 0) x.shiftLeft(&x, @intCast(shift)) else y.shiftLeft(&y, @intCast(-shift))) catch {
        _ = th.outOfMemory();
        return null;
    };
    var q = Managed.init(th.rt.gpa) catch {
        _ = th.outOfMemory();
        return null;
    };
    defer q.deinit();
    var r = Managed.init(th.rt.gpa) catch {
        _ = th.outOfMemory();
        return null;
    };
    defer r.deinit();
    q.divTrunc(&r, &x, &y) catch {
        _ = th.outOfMemory();
        return null;
    };
    if (!r.eqlZero()) {
        // 余りがあれば、最下位のビットを立てる（q は 64 ビット以上あるので、立てたビットは丸めの判断にだけ使われる）
        q.limbs[0] |= 1;
    }
    // 値は q × 2^-shift。q を、結果の形式で使える精度（非正規化数の範囲では少なくなる）のビットに、ここで1回だけ丸める
    // （浮動小数にしてから ldexp で非正規化数にすると、丸めが2回になる：Codex のレビュー P20 #5）
    const qc = q.toConst();
    const len: isize = @intCast(qc.bitCountAbs());
    const top = len - shift; // 値 < 2^top、値 ≧ 2^(top-1)
    const emin: isize = std.math.floatExponentMin(F); // 最小の正規化数は 2^emin
    const emax: isize = std.math.floatExponentMax(F);
    if (top - 1 > emax) return if (negative) -std.math.inf(F) else std.math.inf(F);
    var prec: isize = mant_bits;
    if (top - 1 < emin) prec -= emin - (top - 1);
    const drop = len - prec; // 捨てるビットの数（q は 66 ビット以上あるので正）
    var kept: u64 = 0;
    if (drop < len) {
        var k = q.toConst().toManaged(th.rt.gpa) catch {
            _ = th.outOfMemory();
            return null;
        };
        defer k.deinit();
        k.shiftRight(&k, @intCast(drop)) catch {
            _ = th.outOfMemory();
            return null;
        };
        kept = k.toConst().toInt(u64) catch unreachable; // prec ≦ 53 ビット
    }
    const round_bit = bitAt(qc, drop - 1);
    const sticky = anyBitBelow(qc, drop - 1);
    if (round_bit and (sticky or kept & 1 != 0)) kept += 1;
    const result = std.math.ldexp(@as(F, @floatFromInt(kept)), @intCast(drop - shift));
    return if (negative) -result else result;
}

/// 非負の整数の i 番目のビット（i < 0 なら偽）
fn bitAt(c: big.Const, i: isize) bool {
    if (i < 0) return false;
    const idx: usize = @intCast(i);
    const limb = idx / @bitSizeOf(usize);
    if (limb >= c.limbs.len) return false;
    return (c.limbs[limb] >> @intCast(idx % @bitSizeOf(usize))) & 1 != 0;
}

/// 非負の整数の、i 番目より下のビットに 1 があるか
fn anyBitBelow(c: big.Const, i: isize) bool {
    if (i <= 0) return false;
    const n: usize = @intCast(i);
    const full = n / @bitSizeOf(usize);
    for (c.limbs[0..@min(full, c.limbs.len)]) |l| if (l != 0) return true;
    if (full >= c.limbs.len) return false;
    const rest: usize = n % @bitSizeOf(usize);
    if (rest == 0) return false;
    const mask = (@as(usize, 1) << @intCast(rest)) - 1;
    return c.limbs[full] & mask != 0;
}

fn exactToFloat(comptime F: type, th: *Thread, v: Value) ?F {
    if (v.isFixnum()) return @floatFromInt(v.asFixnum());
    if (Runtime.kindOf(v) == .bignum) return intToFloat(F, v);
    const p = parts(v);
    return ratToFloat(F, th, p.num, p.den);
}

/// 浮動小数を、正確に同じ値の有理数にする（CLHS rational）
fn floatToRational(th: *Thread, f: f64) Value {
    if (!std.math.isFinite(f)) return th.signal(.floating_point_invalid_operation, "無限大や NaN は有理数に変換できません", Value.unbound, Value.unbound);
    if (f == 0) return Value.fromFixnum(0);
    const fr = std.math.frexp(f); // f = m × 2^e、0.5 ≦ |m| < 1
    const mant: i64 = @intFromFloat(std.math.ldexp(fr.significand, 53));
    const e2: i32 = fr.exponent - 53;
    var m = Managed.initSet(th.rt.gpa, mant) catch return th.outOfMemory();
    if (e2 >= 0) {
        m.shiftLeft(&m, @intCast(e2)) catch {
            m.deinit();
            return th.outOfMemory();
        };
        return finish(th, &m);
    }
    const n = finish(th, &m);
    if (n == Value.unwind) return n;
    var d = Managed.initSet(th.rt.gpa, @as(i64, 1)) catch return th.outOfMemory();
    d.shiftLeft(&d, @intCast(-e2)) catch {
        d.deinit();
        return th.outOfMemory();
    };
    const dv = finish(th, &d);
    if (dv == Value.unwind) return dv;
    return makeRational(th, n, dv);
}

// ---------------------------------------------------------------------------
// 数の種類をそろえる

const Kind = enum { exact, single, double };

fn kindOf2(a: Num, b: Num) Kind {
    if (a == .double or b == .double) return .double;
    if (a == .single or b == .single) return .single;
    return .exact;
}

fn exactValue(n: Num) Value {
    return switch (n) {
        .fix => |i| Value.fromFixnum(i),
        .big => |v| v,
        .ratio => |v| v,
        else => unreachable,
    };
}

fn toF64(th: *Thread, n: Num) ?f64 {
    return switch (n) {
        .single => |f| f,
        .double => |f| f,
        else => exactToFloat(f64, th, exactValue(n)),
    };
}

/// 数を、正しく丸めた f64 にする（溢れは無限大）。equalp のハッシュ値に使う：= で等しい数は同じ値になる（Phase 21）。
/// メモリが足りなければ null（エラーを記録済み）
pub fn hashF64(th: *Thread, v: Value) ?f64 {
    return toF64(th, toNum(v).?);
}

/// (= a b)。どちらも数であること。メモリが足りなければ null（エラーを記録済み）
pub fn numEqual(th: *Thread, a: Value, b: Value) ?bool {
    if (a.isFixnum() and b.isFixnum()) return a == b;
    if (Runtime.kindOf(a) == .complex or Runtime.kindOf(b) == .complex) {
        const x = split(a);
        const y = split(b);
        return (numEqual(th, x.re, y.re) orelse return null) and (numEqual(th, x.im, y.im) orelse return null);
    }
    const o = compareNum(th, toNum(a).?, toNum(b).?) orelse return null;
    return o == .eq;
}

/// 実数を single-float にする（format の ~F など。有理数は正しく丸める）
pub fn toSingleFloat(th: *Thread, v: Value) ?f32 {
    return toF32(th, toNum(v).?);
}

fn toF32(th: *Thread, n: Num) ?f32 {
    return switch (n) {
        .single => |f| f,
        .double => |f| @floatCast(f),
        else => exactToFloat(f32, th, exactValue(n)),
    };
}

// ---------------------------------------------------------------------------
// 2 引数の演算（VM・ネイティブの高速経路の後ろ盾にもする）

const Arith = enum { add, sub, mul };

fn arith(th: *Thread, comptime op: Arith, a: Value, b: Value) Value {
    const binary: Binary = switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
    };
    const x = toNum(a) orelse return complexOp(th, binary, a, b);
    const y = toNum(b) orelse return complexOp(th, binary, a, b);
    switch (kindOf2(x, y)) {
        .exact => {
            if (isInteger(x) and isInteger(y)) return intArith(th, switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
            }, a, b);
            return ratArith(th, switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
            }, a, b);
        },
        .single => {
            const p = toF32(th, x) orelse return Value.unwind;
            const q = toF32(th, y) orelse return Value.unwind;
            return single(th, switch (op) {
                .add => p + q,
                .sub => p - q,
                .mul => p * q,
            });
        },
        .double => {
            const p = toF64(th, x) orelse return Value.unwind;
            const q = toF64(th, y) orelse return Value.unwind;
            return double(th, switch (op) {
                .add => p + q,
                .sub => p - q,
                .mul => p * q,
            });
        },
    }
}

pub fn add2(th: *Thread, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) return fromI128(th, @as(i128, a.asFixnum()) + b.asFixnum());
    return arith(th, .add, a, b);
}

pub fn sub2(th: *Thread, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) return fromI128(th, @as(i128, a.asFixnum()) - b.asFixnum());
    return arith(th, .sub, a, b);
}

pub fn mul2(th: *Thread, a: Value, b: Value) Value {
    return arith(th, .mul, a, b);
}

pub fn div2(th: *Thread, a: Value, b: Value) Value {
    const x = toNum(a) orelse return complexOp(th, .div, a, b);
    const y = toNum(b) orelse return complexOp(th, .div, a, b);
    switch (kindOf2(x, y)) {
        .exact => {
            if (isInteger(y) and intSign(b) == 0) return divisionByZeroOp(th, "/", a, b);
            if (x == .fix and y == .fix and @rem(x.fix, y.fix) == 0)
                return fromI128(th, @divTrunc(x.fix, y.fix));
            if (isInteger(x) and isInteger(y)) return makeRational(th, a, b);
            return ratArith(th, .div, a, b);
        },
        .single => {
            const p = toF32(th, x) orelse return Value.unwind;
            const q = toF32(th, y) orelse return Value.unwind;
            if (q == 0) return divisionByZeroOp(th, "/", Value.fromSingle(p), Value.fromSingle(q));
            return single(th, p / q);
        },
        .double => {
            const p = toF64(th, x) orelse return Value.unwind;
            const q = toF64(th, y) orelse return Value.unwind;
            if (q == 0) {
                const pd = th.rt.makeDouble(p) catch return th.outOfMemory();
                const qd = th.rt.makeDouble(q) catch return th.outOfMemory();
                return divisionByZeroOp(th, "/", pd, qd);
            }
            return double(th, p / q);
        },
    }
}

/// 整数と浮動小数を正確に比べる（浮動小数を有理数とみなす。CLHS 12.1.4.1.1）
fn cmpIntFloat(i: i64, f: f64) std.math.Order {
    std.debug.assert(!std.math.isNan(f));
    // fixnum は ±2^61 に収まるので、±2^62 の外の浮動小数とは大小が決まる
    if (f >= 0x1p62) return .lt;
    if (f <= -0x1p62) return .gt;
    const fl = @floor(f);
    const t: i64 = @intFromFloat(fl);
    if (i < t) return .lt;
    if (i > t) return .gt;
    return if (f > fl) .lt else .eq;
}

/// 正確な数と浮動小数の比較（浮動小数を正確な有理数にして比べる）
fn cmpExactFloat(th: *Thread, v: Value, f: f64) ?std.math.Order {
    if (v.isFixnum()) return cmpIntFloat(v.asFixnum(), f);
    if (std.math.isInf(f)) return if (f > 0) .lt else .gt;
    const r = floatToRational(th, f);
    if (r == Value.unwind) return null;
    return ratOrder(th, v, r);
}

fn compareNum(th: *Thread, a: Num, b: Num) ?std.math.Order {
    if (isExact(a) and isExact(b)) {
        if (a == .fix and b == .fix) return std.math.order(a.fix, b.fix);
        return ratOrder(th, exactValue(a), exactValue(b));
    }
    if (isExact(a)) return cmpExactFloat(th, exactValue(a), toF64(th, b).?);
    if (isExact(b)) return (cmpExactFloat(th, exactValue(b), toF64(th, a).?) orelse return null).invert();
    // single と double の比較も、値をそのまま（f64 は f32 を正確に表せる）比べる
    return std.math.order(toF64(th, a).?, toF64(th, b).?);
}

pub const Cmp = enum { eq, lt, gt, le, ge };

fn holds(comptime c: Cmp, o: std.math.Order) bool {
    return switch (c) {
        .eq => o == .eq,
        .lt => o == .lt,
        .gt => o == .gt,
        .le => o != .gt,
        .ge => o != .lt,
    };
}

pub fn compare2(th: *Thread, comptime c: Cmp, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) {
        return th.rt.boolean(holds(c, std.math.order(a.asFixnum(), b.asFixnum())));
    }
    const x = (if (c == .eq) toNum(a) else realArg(th, a)) orelse return if (c == .eq) complexEqual(th, a, b) else Value.unwind;
    const y = (if (c == .eq) toNum(b) else realArg(th, b)) orelse return if (c == .eq) complexEqual(th, a, b) else Value.unwind;
    const o = compareNum(th, x, y) orelse return Value.unwind;
    return th.rt.boolean(holds(c, o));
}

// ---------------------------------------------------------------------------
// プリミティブ（引数の個数は呼び出し側で検査済み）

pub fn plus(th: *Thread, args: []const Value) Value {
    if (args.len == 0) return Value.fromFixnum(0);
    if (args.len == 1) {
        if (!isNumber(args[0])) return th.typeError(args[0], th.rt.syms.number);
        return args[0];
    }
    var acc = args[0];
    for (args[1..]) |x| {
        acc = add2(th, acc, x);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

pub fn times(th: *Thread, args: []const Value) Value {
    if (args.len == 0) return Value.fromFixnum(1);
    if (args.len == 1) {
        if (!isNumber(args[0])) return th.typeError(args[0], th.rt.syms.number);
        return args[0];
    }
    var acc = args[0];
    for (args[1..]) |x| {
        acc = mul2(th, acc, x);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

/// 符号を反転する（(- 0.0) は -0.0。0 からの引き算とは違う）
fn negate(th: *Thread, v: Value) Value {
    if (Runtime.kindOf(v) == .complex) {
        const z = split(v);
        return combine(th, negate(th, z.re), negate(th, z.im));
    }
    const x = numArg(th, v) orelse return Value.unwind;
    return switch (x) {
        .fix, .big => intNeg(th, v),
        .ratio => blk: {
            const p = parts(v);
            const n = intNeg(th, p.num);
            if (n == Value.unwind) break :blk n;
            break :blk th.rt.makeRatioRaw(n, p.den) catch th.outOfMemory();
        },
        .single => |f| Value.fromSingle(-f),
        .double => |f| double(th, -f),
    };
}

pub fn minus(th: *Thread, args: []const Value) Value {
    if (args.len == 1) return negate(th, args[0]);
    var acc = args[0];
    for (args[1..]) |x| {
        acc = sub2(th, acc, x);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

pub fn divide(th: *Thread, args: []const Value) Value {
    if (args.len == 1) return div2(th, Value.fromFixnum(1), args[0]);
    var acc = args[0];
    for (args[1..]) |x| {
        acc = div2(th, acc, x);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

pub fn onePlus(th: *Thread, args: []const Value) Value {
    return add2(th, args[0], Value.fromFixnum(1));
}

pub fn oneMinus(th: *Thread, args: []const Value) Value {
    return sub2(th, args[0], Value.fromFixnum(1));
}

/// = < > <= >=：隣り合う組がすべて成り立つか。すべての引数の型を検査する
fn chain(th: *Thread, comptime c: Cmp, args: []const Value) Value {
    if (args.len == 1) {
        if (c == .eq) {
            if (!isNumber(args[0])) return th.typeError(args[0], th.rt.syms.number);
        } else _ = realArg(th, args[0]) orelse return Value.unwind;
        return th.rt.t;
    }
    var result = true;
    for (args[0 .. args.len - 1], args[1..]) |a, b| {
        const r = compare2(th, c, a, b);
        if (r == Value.unwind) return r;
        if (r == Value.nil) result = false;
    }
    return th.rt.boolean(result);
}

pub fn numEq(th: *Thread, args: []const Value) Value {
    return chain(th, .eq, args);
}
pub fn lessThan(th: *Thread, args: []const Value) Value {
    return chain(th, .lt, args);
}
pub fn greaterThan(th: *Thread, args: []const Value) Value {
    return chain(th, .gt, args);
}
pub fn lessEq(th: *Thread, args: []const Value) Value {
    return chain(th, .le, args);
}
pub fn greaterEq(th: *Thread, args: []const Value) Value {
    return chain(th, .ge, args);
}

/// /=：すべての組が異なるか
pub fn numNe(th: *Thread, args: []const Value) Value {
    for (args) |a| if (!isNumber(a)) return th.typeError(a, th.rt.syms.number);
    for (args, 0..) |a, i| {
        for (args[i + 1 ..]) |b| {
            if (numEqual(th, a, b) orelse return Value.unwind) return Value.nil;
        }
    }
    return th.rt.t;
}

// ---------------------------------------------------------------------------
// 述語・max・min・abs（Phase 19、Phase 20 で数の階層に広げた）

fn sign(n: Num) i2 {
    return switch (n) {
        .fix, .big => intSign(exactValue(n)),
        .ratio => |v| intSign(parts(v).num),
        .single => |f| if (f > 0) 1 else if (f < 0) -1 else 0,
        .double => |f| if (f > 0) 1 else if (f < 0) -1 else 0,
    };
}

pub fn evenp(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    return th.rt.boolean(!intIsOdd(args[0]));
}

pub fn oddp(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    return th.rt.boolean(intIsOdd(args[0]));
}

pub fn zerop(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return complexEqual(th, args[0], zero);
    const n = numArg(th, args[0]) orelse return Value.unwind;
    return th.rt.boolean(sign(n) == 0);
}

pub fn plusp(th: *Thread, args: []const Value) Value {
    const n = realArg(th, args[0]) orelse return Value.unwind;
    return th.rt.boolean(sign(n) > 0);
}

pub fn minusp(th: *Thread, args: []const Value) Value {
    const n = realArg(th, args[0]) orelse return Value.unwind;
    return th.rt.boolean(sign(n) < 0);
}

/// max・min：引数のうち最大（最小）のものを返す（SBCL 2.6.7 と同じく、引数そのものを返す。浮動小数への変換はしない）
fn extremum(th: *Thread, comptime c: Cmp, args: []const Value) Value {
    var best = args[0];
    _ = realArg(th, best) orelse return Value.unwind;
    for (args[1..]) |a| {
        _ = realArg(th, a) orelse return Value.unwind;
        const r = compare2(th, c, a, best);
        if (r == Value.unwind) return r;
        if (r != Value.nil) best = a;
    }
    return best;
}

pub fn max(th: *Thread, args: []const Value) Value {
    return extremum(th, .gt, args);
}

pub fn min(th: *Thread, args: []const Value) Value {
    return extremum(th, .lt, args);
}

pub fn abs(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) {
        const z = cart(th, args[0]) orelse return Value.unwind;
        return floatResult(th, z.d, z.mag());
    }
    const n = numArg(th, args[0]) orelse return Value.unwind;
    return switch (n) {
        .single => |f| single(th, @abs(f)),
        .double => |f| double(th, @abs(f)),
        else => if (sign(n) < 0) negate(th, args[0]) else args[0],
    };
}

// ---------------------------------------------------------------------------
// 整数の割り算：floor・ceiling・truncate・round（2つの値：商と余り）、mod・rem（Phase 20）

/// x を y で割った商（整数）と余り（x - 商×y）。y が省略されたら 1
fn quotient(th: *Thread, xv: Value, yv: Value, mode: DivMode) ?QR {
    const x = realArg(th, xv) orelse return null;
    const y = realArg(th, yv) orelse return null;
    switch (kindOf2(x, y)) {
        .exact => {
            if (sign(y) == 0) {
                // SBCL 2.6.7 は floor・mod なども、演算を / として報告する
                _ = divisionByZeroOp(th, "/", xv, yv);
                return null;
            }
            if (isInteger(x) and isInteger(y)) return intDivMod(th, xv, yv, mode);
            // 有理数：(xn/xd) / (yn/yd) の商は (xn*yd) / (xd*yn) を整数で割ったもの。余りは x - 商×y
            const px = parts(xv);
            const py = parts(yv);
            var n = intArith(th, .mul, px.num, py.den);
            if (n == Value.unwind) return null;
            var d = intArith(th, .mul, px.den, py.num);
            if (d == Value.unwind) return null;
            if (intSign(d) < 0) {
                n = intNeg(th, n);
                if (n == Value.unwind) return null;
                d = intNeg(th, d);
                if (d == Value.unwind) return null;
            }
            const qr = intDivMod(th, n, d, mode) orelse return null;
            const qy = ratArith(th, .mul, qr.q, yv);
            if (qy == Value.unwind) return null;
            const r = ratArith(th, .sub, xv, qy);
            if (r == Value.unwind) return null;
            return .{ .q = qr.q, .r = r };
        },
        inline .single, .double => |k| {
            const F = if (k == .single) f32 else f64;
            const p: F = (if (k == .single) toF32(th, x) else toF64(th, x)) orelse return null;
            const q: F = (if (k == .single) toF32(th, y) else toF64(th, y)) orelse return null;
            if (q == 0) {
                const pv = if (k == .single) Value.fromSingle(p) else th.rt.makeDouble(p) catch {
                    _ = th.outOfMemory();
                    return null;
                };
                const qv = if (k == .single) Value.fromSingle(q) else th.rt.makeDouble(q) catch {
                    _ = th.outOfMemory();
                    return null;
                };
                _ = divisionByZeroOp(th, "/", pv, qv);
                return null;
            }
            const t = p / q;
            // 商が浮動小数で表せなければ、浮動小数の溢れ（SBCL 2.6.7 と同じ。Codex のレビュー P20 #2）
            if (std.math.isInf(t) or std.math.isNan(t)) {
                _ = th.signal(.floating_point_overflow, "浮動小数の演算が溢れました", Value.unbound, Value.unbound);
                return null;
            }
            const qf: F = switch (mode) {
                .floor => @floor(t),
                .ceiling => @ceil(t),
                .truncate => @trunc(t),
                .round => roundEven(F, t),
            };
            const qi = floatToRational(th, qf);
            if (qi == Value.unwind) return null;
            const r = if (k == .single) single(th, p - qf * q) else double(th, p - qf * q);
            if (r == Value.unwind) return null;
            return .{ .q = qi, .r = r };
        },
    }
}

/// 最も近い整数（ちょうど半分なら偶数）
fn roundEven(comptime F: type, t: F) F {
    const r = @round(t); // 半分は 0 から遠い方
    if (@abs(t - @trunc(t)) == 0.5 and @mod(r, 2) != 0) return r - std.math.sign(t);
    return r;
}

pub fn makeFloatDivision(comptime mode: DivMode) fn (*Thread, []const Value) Value {
    return struct {
        fn f(th: *Thread, args: []const Value) Value {
            const y = if (args.len == 2) args[1] else Value.fromFixnum(1);
            const qr = quotient(th, args[0], y, mode) orelse return Value.unwind;
            const wide = Runtime.kindOf(qr.r) == .double_float;
            const neg = negativeSign(toNum(args[0]).?) != negativeSign(toNum(y).?);
            const q = if (qr.q == Value.fromFixnum(0) and neg)
                floatResult(th, wide, -0.0)
            else if (wide)
                double(th, intToFloat(f64, qr.q))
            else
                single(th, intToFloat(f32, qr.q));
            if (q == Value.unwind) return q;
            th.mv[1] = qr.r;
            th.mv_count = 2;
            return q;
        }
    }.f;
}

fn negativeSign(n: Num) bool {
    return switch (n) {
        .single => |v| std.math.signbit(v),
        .double => |v| std.math.signbit(v),
        else => sign(n) < 0,
    };
}

const FloatOp = enum { decode_float, integer_decode_float, float_radix, float_digits, float_precision, float_sign, scale_float };

fn floatArg(th: *Thread, v: Value) ?Num {
    if (toNum(v)) |n| if (n == .single or n == .double) return n;
    _ = th.typeError(v, cl(th, "FLOAT"));
    return null;
}

pub fn makeFloatOp(comptime op: FloatOp) fn (*Thread, []const Value) Value {
    return struct {
        fn f(th: *Thread, args: []const Value) Value {
            const a = floatArg(th, args[0]) orelse return Value.unwind;
            const wide = a == .double;
            const x: f64 = if (wide) a.double else a.single;
            const digits: i32 = if (wide) 53 else 24;
            switch (op) {
                .float_radix => return Value.fromFixnum(2),
                .float_digits => return Value.fromFixnum(digits),
                .float_sign => {
                    const b = if (args.len == 2) floatArg(th, args[1]) orelse return Value.unwind else a;
                    const mag: f64 = if (args.len == 1) 1 else if (b == .double) @abs(b.double) else @abs(b.single);
                    return floatResult(th, wide or b == .double, if (negativeSign(a)) -mag else mag);
                },
                .scale_float => {
                    _ = integerArg(th, args[1]) orelse return Value.unwind;
                    if (x == 0) return args[0];
                    // double の最大値と最小の非正規化数の指数差も 4096 未満。
                    const k: i32 = if (args[1].isFixnum())
                        @intCast(std.math.clamp(args[1].asFixnum(), -4096, 4096))
                    else if (intSign(args[1]) < 0) -4096 else 4096;
                    return floatResult(th, wide, std.math.ldexp(x, k));
                },
                else => {},
            }
            const fr = std.math.frexp(@abs(x));
            const e = if (x == 0) 0 else fr.exponent;
            const precision = if (x == 0) 0 else @min(digits, e + @as(i32, if (wide) 1074 else 149));
            if (op == .float_precision) return Value.fromFixnum(precision);
            const s: i64 = if (negativeSign(a)) -1 else 1;
            const integer = op == .integer_decode_float;
            const m = if (integer) Value.fromFixnum(@intFromFloat(std.math.ldexp(fr.significand, precision))) else floatResult(th, wide, fr.significand);
            if (m == Value.unwind) return m;
            const sv = if (integer) Value.fromFixnum(s) else floatResult(th, wide, @floatFromInt(s));
            if (sv == Value.unwind) return sv;
            th.mv[1] = Value.fromFixnum(if (integer) e - precision else e);
            th.mv[2] = sv;
            th.mv_count = 3;
            return m;
        }
    }.f;
}

fn divisionFn(th: *Thread, args: []const Value, mode: DivMode) Value {
    const y = if (args.len > 1) args[1] else Value.fromFixnum(1);
    const qr = quotient(th, args[0], y, mode) orelse return Value.unwind;
    th.mv[1] = qr.r;
    th.mv_count = 2;
    return qr.q;
}

pub fn floor(th: *Thread, args: []const Value) Value {
    return divisionFn(th, args, .floor);
}
pub fn ceiling(th: *Thread, args: []const Value) Value {
    return divisionFn(th, args, .ceiling);
}
pub fn truncate(th: *Thread, args: []const Value) Value {
    return divisionFn(th, args, .truncate);
}
pub fn round(th: *Thread, args: []const Value) Value {
    return divisionFn(th, args, .round);
}

/// mod（floor の余り）・rem（truncate の余り）
pub fn mod(th: *Thread, args: []const Value) Value {
    return (quotient(th, args[0], args[1], .floor) orelse return Value.unwind).r;
}

pub fn rem(th: *Thread, args: []const Value) Value {
    return (quotient(th, args[0], args[1], .truncate) orelse return Value.unwind).r;
}

// ---------------------------------------------------------------------------
// gcd・lcm・numerator・denominator・rational・float と型の述語（Phase 20）

pub fn gcd(th: *Thread, args: []const Value) Value {
    var acc = Value.fromFixnum(0);
    for (args) |a| {
        _ = integerArg(th, a) orelse return Value.unwind;
        acc = intGcd(th, acc, a);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

pub fn lcm(th: *Thread, args: []const Value) Value {
    var acc = Value.fromFixnum(1);
    for (args) |a| {
        _ = integerArg(th, a) orelse return Value.unwind;
        if (intSign(a) == 0) {
            acc = Value.fromFixnum(0);
            continue;
        }
        if (intSign(acc) == 0) continue;
        const g = intGcd(th, acc, a);
        if (g == Value.unwind) return g;
        const p = intArith(th, .mul, acc, a);
        if (p == Value.unwind) return p;
        acc = (intDivMod(th, p, g, .truncate) orelse return Value.unwind).q;
        if (intSign(acc) < 0) acc = intNeg(th, acc);
        if (acc == Value.unwind) return acc;
    }
    if (args.len == 1 and intSign(acc) < 0) return intNeg(th, acc);
    return acc;
}

pub fn numerator(th: *Thread, args: []const Value) Value {
    _ = rationalArg(th, args[0]) orelse return Value.unwind;
    return parts(args[0]).num;
}

pub fn denominator(th: *Thread, args: []const Value) Value {
    _ = rationalArg(th, args[0]) orelse return Value.unwind;
    return parts(args[0]).den;
}

pub fn rational(th: *Thread, args: []const Value) Value {
    const n = realArg(th, args[0]) orelse return Value.unwind;
    return switch (n) {
        .single => |f| floatToRational(th, f),
        .double => |f| floatToRational(th, f),
        else => args[0],
    };
}

/// (float 数 [見本])：見本がなければ single-float（既に浮動小数ならそのまま）、あれば見本と同じ形式
pub fn float(th: *Thread, args: []const Value) Value {
    const n = realArg(th, args[0]) orelse return Value.unwind;
    var to_double = n == .double;
    if (args.len > 1) {
        const p = toNum(args[1]);
        if (p == null or !(p.? == .single or p.? == .double)) return th.typeError(args[1], cl(th, "FLOAT"));
        to_double = p.? == .double;
    } else if (n == .single or n == .double) return args[0];
    if (to_double) return double(th, toF64(th, n) orelse return Value.unwind);
    return single(th, toF32(th, n) orelse return Value.unwind);
}

pub fn integerp(th: *Thread, args: []const Value) Value {
    const n = toNum(args[0]);
    return th.rt.boolean(n != null and isInteger(n.?));
}

pub fn rationalp(th: *Thread, args: []const Value) Value {
    const n = toNum(args[0]);
    return th.rt.boolean(n != null and isExact(n.?));
}

pub fn floatp(th: *Thread, args: []const Value) Value {
    const n = toNum(args[0]);
    return th.rt.boolean(n != null and (n.? == .single or n.? == .double));
}

pub fn realp(th: *Thread, args: []const Value) Value {
    return th.rt.boolean(toNum(args[0]) != null);
}

pub fn complexp(th: *Thread, args: []const Value) Value {
    return th.rt.boolean(Runtime.kindOf(args[0]) == .complex);
}

// ---------------------------------------------------------------------------
// expt・sqrt・isqrt・exp・log・三角関数（Phase 20）

/// 浮動小数の関数の結果の形式：引数に double-float があれば double-float、そうでなければ single-float
fn floatResult(th: *Thread, is_double: bool, f: f64) Value {
    if (is_double) return double(th, f);
    return single(th, @floatCast(f));
}

/// 正確な数の、正の整数乗（2乗を繰り返す）
fn exactPow(th: *Thread, base: Value, n: u64) Value {
    if (base.isFixnum() or Runtime.kindOf(base) == .bignum) {
        if (n <= std.math.maxInt(u32)) {
            var b = toManaged(th, base) orelse return Value.unwind;
            defer b.deinit();
            var r = Managed.init(th.rt.gpa) catch return th.outOfMemory();
            r.pow(&b, @intCast(n)) catch {
                r.deinit();
                return th.outOfMemory();
            };
            return finish(th, &r);
        }
    }
    var result = Value.fromFixnum(1);
    var b = base;
    var e = n;
    while (e > 0) : (e >>= 1) {
        if (e & 1 != 0) {
            result = mul2(th, result, b);
            if (result == Value.unwind) return result;
        }
        if (e > 1) {
            b = mul2(th, b, b);
            if (b == Value.unwind) return b;
        }
    }
    return result;
}

pub fn expt(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex or Runtime.kindOf(args[1]) == .complex) return power(th, args);
    const b = numArg(th, args[0]) orelse return Value.unwind;
    const p = numArg(th, args[1]) orelse return Value.unwind;
    if (isInteger(p)) {
        if (p == .big) {
            // 底が 0・1・-1 でなければ、結果は表せないほど大きい（または小さい）
            if (isExact(b) and (sign(b) == 0 or (b == .fix and (b.fix == 1 or b.fix == -1)))) {
                if (b == .fix and b.fix == -1) return Value.fromFixnum(if (intIsOdd(args[1])) -1 else 1);
                if (sign(b) == 0 and intSign(args[1]) < 0) return divisionByZeroOp(th, "EXPT", args[0], args[1]);
                return args[0];
            }
            if (b == .single or b == .double) return floatResult(th, b == .double, std.math.pow(f64, toF64(th, b).?, intToFloat(f64, args[1])));
            return th.signal(.storage_condition, "EXPT の結果が大きすぎます", args[1], Value.unbound);
        }
        const n = p.fix;
        if (isExact(b)) {
            if (n == 0) return Value.fromFixnum(1);
            if (n > 0) return exactPow(th, args[0], @intCast(n));
            if (sign(b) == 0) return divisionByZeroOp(th, "EXPT", args[0], args[1]);
            const d = exactPow(th, args[0], @intCast(-n));
            if (d == Value.unwind) return d;
            return div2(th, Value.fromFixnum(1), d);
        }
        // 浮動小数の整数乗（(expt x 0) は x の形式の 1）
        return floatResult(th, b == .double, std.math.pow(f64, toF64(th, b).?, @floatFromInt(n)));
    }
    // 指数が比・浮動小数：結果は浮動小数。指数が 0 なら 1、底が 0 なら指数の正負で 0 か 0 除算、負の底は複素数になる
    // （SBCL 2.6.7 と同じ。Codex のレビュー P20 #3）
    const is_double = b == .double or p == .double;
    if (sign(p) == 0) return floatResult(th, is_double, 1);
    if (sign(b) == 0) {
        if (sign(p) < 0) return divisionByZeroOp(th, "EXPT", args[0], args[1]);
        return floatResult(th, is_double, 0);
    }
    const bf = toF64(th, b) orelse return Value.unwind;
    const pf = toF64(th, p) orelse return Value.unwind;
    // 負の底でも、指数が整数の値の浮動小数なら実数になる（(expt -2 2.0) は 4.0。SBCL と同じ。Codex のレビュー 0.3 #8）
    if (sign(b) < 0 and !((p == .single or p == .double) and std.math.isFinite(pf) and @trunc(pf) == pf)) return power(th, args);
    return floatResult(th, is_double, std.math.pow(f64, bf, pf));
}

pub fn sqrt(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .sqrt);
    const n = numArg(th, args[0]) orelse return Value.unwind;
    if (sign(n) < 0) return transcend(th, args[0], .sqrt);
    const f = toF64(th, n) orelse return Value.unwind;
    return floatResult(th, n == .double, @sqrt(f));
}

pub fn isqrt(th: *Thread, args: []const Value) Value {
    const n = integerArg(th, args[0]) orelse return Value.unwind;
    if (sign(n) < 0) return th.typeError(args[0], cl(th, "UNSIGNED-BYTE"));
    if (n == .fix) return Value.fromFixnum(@intCast(std.math.sqrt(@as(u64, @intCast(n.fix)))));
    var x = toManaged(th, args[0]) orelse return Value.unwind;
    defer x.deinit();
    var r = Managed.init(th.rt.gpa) catch return th.outOfMemory();
    r.sqrt(&x) catch {
        r.deinit();
        return th.outOfMemory();
    };
    return finish(th, &r);
}

/// 実数1つを取り、浮動小数を返す関数
fn floatFn(th: *Thread, v: Value, comptime f: fn (f64) f64) Value {
    const n = numArg(th, v) orelse return Value.unwind;
    const x = toF64(th, n) orelse return Value.unwind;
    return floatResult(th, n == .double, f(x));
}

fn expF(x: f64) f64 {
    return @exp(x);
}
fn sinF(x: f64) f64 {
    return @sin(x);
}
fn cosF(x: f64) f64 {
    return @cos(x);
}
fn tanF(x: f64) f64 {
    return @tan(x);
}
fn asinF(x: f64) f64 {
    return std.math.asin(x);
}
fn acosF(x: f64) f64 {
    return std.math.acos(x);
}

pub fn exp(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .exp);
    return floatFn(th, args[0], expF);
}
pub fn sin(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .sin);
    return floatFn(th, args[0], sinF);
}
pub fn cos(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .cos);
    return floatFn(th, args[0], cosF);
}
pub fn tan(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .tan);
    return floatFn(th, args[0], tanF);
}

fn arcFn(th: *Thread, v: Value, comptime f: fn (f64) f64) Value {
    const n = numArg(th, v) orelse return Value.unwind;
    const x = toF64(th, n) orelse return Value.unwind;
    if (x > 1 or x < -1) return if (f == asinF) transcend(th, v, .asin) else transcend(th, v, .acos);
    return floatResult(th, n == .double, f(x));
}

pub fn asin(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .asin);
    return arcFn(th, args[0], asinF);
}
pub fn acos(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .acos);
    return arcFn(th, args[0], acosF);
}

/// (atan y [x])
pub fn atan(th: *Thread, args: []const Value) Value {
    if (args.len == 1 and Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .atan);
    const y = realArg(th, args[0]) orelse return Value.unwind;
    const yf = toF64(th, y) orelse return Value.unwind;
    if (args.len == 1) return floatResult(th, y == .double, std.math.atan(yf));
    const x = realArg(th, args[1]) orelse return Value.unwind;
    const xf = toF64(th, x) orelse return Value.unwind;
    return floatResult(th, y == .double or x == .double, std.math.atan2(yf, xf));
}

/// 正の整数の自然対数。浮動小数で表せない大きさの整数も、仮数と2進の指数に分けて求める（Codex のレビュー P20 #7）
fn intLog(th: *Thread, v: Value) ?f64 {
    if (v.isFixnum()) return @log(@as(f64, @floatFromInt(v.asFixnum())));
    const len = bitLength(v);
    if (len <= 1000) return @log(intToFloat(f64, v));
    var m = toManaged(th, v) orelse return null;
    defer m.deinit();
    const sh = len - 64;
    m.shiftRight(&m, sh) catch {
        _ = th.outOfMemory();
        return null;
    };
    return @log(m.toConst().toFloat(f64, .nearest_even)[0]) + @as(f64, @floatFromInt(sh)) * std.math.ln2;
}

/// 正の数の自然対数（正確な数は、分子と分母を別に求めて、途中の溢れを避ける）
fn positiveLog(th: *Thread, n: Num) ?f64 {
    return switch (n) {
        .fix, .big => intLog(th, exactValue(n)),
        .ratio => |v| blk: {
            const p = parts(v);
            const a = intLog(th, p.num) orelse break :blk null;
            const b = intLog(th, p.den) orelse break :blk null;
            break :blk a - b;
        },
        .single => |f| @log(@as(f64, f)),
        .double => |f| @log(f),
    };
}

fn logOperand(th: *Thread, v: Value, wide: bool) Value {
    if (wide and Runtime.kindOf(split(v).re) != .double_float) {
        if (Runtime.kindOf(v) == .complex) {
            const z = cart(th, v) orelse return Value.unwind;
            if (z.x == 0 and z.y == 0) return divisionByZero(th);
            return emit(th, true, xy(z.logMagnitude(), z.angle()));
        }
        const a = toNum(v).?;
        if (sign(a) == 0) return divisionByZero(th);
        const mag = if (sign(a) < 0) negate(th, v) else v;
        if (mag == Value.unwind) return mag;
        const r = positiveLog(th, toNum(mag).?) orelse return Value.unwind;
        return if (sign(a) < 0) emit(th, true, xy(r, std.math.pi)) else double(th, r);
    }
    return log(th, &.{v});
}

/// (log 数 [底])：0 は division-by-zero、負の数は複素数
pub fn log(th: *Thread, args: []const Value) Value {
    if (args.len == 2) {
        const x = numArg(th, split(args[0]).re) orelse return Value.unwind;
        const y = numArg(th, split(args[1]).re) orelse return Value.unwind;
        if (sign(y) == 0 and sign(toNum(split(args[1]).im).?) == 0) return floatResult(th, x == .double or y == .double, 0);
        if (Runtime.kindOf(args[0]) == .complex or Runtime.kindOf(args[1]) == .complex or sign(x) < 0 or sign(y) < 0) {
            const wide = x == .double or y == .double;
            const l = logOperand(th, args[0], wide);
            if (l == Value.unwind) return l;
            const base = logOperand(th, args[1], wide);
            if (base == Value.unwind) return base;
            if (toNum(base)) |b| {
                if (sign(b) == 0 and (sign(toNum(split(l).im).?) != 0 or sign(toNum(split(l).re).?) != 0))
                    return divisionByZeroOp(th, "/", l, base);
            }
            return div2(th, l, base);
        }
    }
    if (Runtime.kindOf(args[0]) == .complex) return transcend(th, args[0], .log);
    const n = numArg(th, args[0]) orelse return Value.unwind;
    if (sign(n) < 0) {
        const magnitude = negate(th, args[0]);
        if (magnitude == Value.unwind) return magnitude;
        const r = positiveLog(th, toNum(magnitude).?) orelse return Value.unwind;
        return emit(th, n == .double, xy(r, std.math.pi));
    }
    if (sign(n) == 0) return divisionByZero(th);
    const x = positiveLog(th, n) orelse return Value.unwind;
    if (args.len == 1) return floatResult(th, n == .double, x);
    const b = numArg(th, args[1]) orelse return Value.unwind;
    const lb = positiveLog(th, b) orelse return Value.unwind;
    return floatResult(th, n == .double or b == .double, x / lb);
}

// ---------------------------------------------------------------------------
// ビット演算（2の補数の意味。Phase 20）

const BitOp = enum { @"and", @"or", xor };

fn bitOp2(th: *Thread, comptime op: BitOp, a: Value, b: Value) Value {
    if (a.isFixnum() and b.isFixnum()) {
        const x = a.asFixnum();
        const y = b.asFixnum();
        return Value.fromFixnum(switch (op) {
            .@"and" => x & y,
            .@"or" => x | y,
            .xor => x ^ y,
        });
    }
    var x = toManaged(th, a) orelse return Value.unwind;
    defer x.deinit();
    var y = toManaged(th, b) orelse return Value.unwind;
    defer y.deinit();
    var r = Managed.init(th.rt.gpa) catch return th.outOfMemory();
    (switch (op) {
        .@"and" => r.bitAnd(&x, &y),
        .@"or" => r.bitOr(&x, &y),
        .xor => r.bitXor(&x, &y),
    }) catch {
        r.deinit();
        return th.outOfMemory();
    };
    return finish(th, &r);
}

fn bitFold(th: *Thread, comptime op: BitOp, args: []const Value) Value {
    var acc = Value.fromFixnum(if (op == .@"and") -1 else 0);
    for (args) |a| {
        _ = integerArg(th, a) orelse return Value.unwind;
        acc = bitOp2(th, op, acc, a);
        if (acc == Value.unwind) return acc;
    }
    return acc;
}

pub fn logand(th: *Thread, args: []const Value) Value {
    return bitFold(th, .@"and", args);
}
pub fn logior(th: *Thread, args: []const Value) Value {
    return bitFold(th, .@"or", args);
}
pub fn logxor(th: *Thread, args: []const Value) Value {
    return bitFold(th, .xor, args);
}

// 幅と位置をそれぞれ制限し、途中のマスクも最大 2 MiB に抑える。
const field_limit = 1 << 23;
const Spec = struct { size: i64, pos: i64 };

fn byteParts(th: *Thread, size: Value, pos: Value) ?Spec {
    for ([_]Value{ size, pos }) |v| {
        if (!v.isFixnum() or v.asFixnum() < 0 or v.asFixnum() > field_limit) {
            _ = th.typeError(v, cl(th, "UNSIGNED-BYTE"));
            return null;
        }
    }
    return .{ .size = size.asFixnum(), .pos = pos.asFixnum() };
}

fn byteSpec(th: *Thread, v: Value) ?Spec {
    if (!v.isCons()) {
        _ = th.typeError(v, cl(th, "CONS"));
        return null;
    }
    const pair = Runtime.consPtr(v);
    return byteParts(th, pair.car, pair.cdr);
}

pub fn byte(th: *Thread, args: []const Value) Value {
    _ = byteParts(th, args[0], args[1]) orelse return Value.unwind;
    return th.rt.cons(args[0], args[1]) catch th.outOfMemory();
}

pub fn checkByte(th: *Thread, args: []const Value) Value {
    _ = byteParts(th, args[0], args[1]) orelse return Value.unwind;
    return args[1];
}

pub fn byteSize(th: *Thread, args: []const Value) Value {
    return Value.fromFixnum((byteSpec(th, args[0]) orelse return Value.unwind).size);
}

pub fn bytePosition(th: *Thread, args: []const Value) Value {
    return Value.fromFixnum((byteSpec(th, args[0]) orelse return Value.unwind).pos);
}

const Field = enum { ldb, ldb_test, mask_field, dpb, deposit_field };

pub fn makeField(comptime op: Field, comptime raw: bool) fn (*Thread, []const Value) Value {
    return struct {
        fn f(th: *Thread, args: []const Value) Value {
            const write = op == .dpb or op == .deposit_field;
            const i: usize = @intFromBool(write);
            const spec = (if (raw) byteParts(th, args[i], args[i + 1]) else byteSpec(th, args[i])) orelse return Value.unwind;
            const x = args[args.len - 1];
            const y = if (write) args[0] else Value.fromFixnum(0);
            _ = integerArg(th, x) orelse return Value.unwind;
            if (write) _ = integerArg(th, y) orelse return Value.unwind;
            const n = spec.size;
            const p = spec.pos;
            if (n == 0) return if (write) x else if (op == .ldb_test) Value.nil else Value.fromFixnum(0);
            if (x.isFixnum() and y.isFixnum()) {
                // 読み出しでは符号拡張、書き込みでは上位の符号ビットが変わらない場合も確保不要。
                const a = x.asFixnum();
                const b = y.asFixnum();
                const shift: u6 = @intCast(@min(p, 63));
                const mask = (@as(i64, 1) << @as(u6, @intCast(@min(n, 63)))) -% 1;
                const low = (a >> shift) & mask;
                if (op == .ldb_test) return th.rt.boolean(low != 0);
                if (op == .ldb and Value.fixnumFits(low)) return Value.fromFixnum(low);
                const max_fixnum = @import("../values/value.zig").most_positive_fixnum;
                if (op == .mask_field and low <= max_fixnum >> shift) return Value.fromFixnum(low << shift);
                if (write) {
                    const source = if (op == .dpb) b else b >> shift;
                    // 61 ビット目以上に書く部分は、すべて元の符号と一致する必要がある。
                    const skip: u6 = @intCast(@max(61 - p, 0));
                    if ((((source ^ (a >> 63)) & mask) >> skip) == 0)
                        return Value.fromFixnum(a ^ ((((a >> shift) ^ source) & mask) << shift));
                }
            }
            const top_bit = ash(th, &.{ Value.fromFixnum(1), Value.fromFixnum(n) });
            if (top_bit == Value.unwind) return top_bit;
            const ones = intArith(th, .sub, top_bit, Value.fromFixnum(1));
            if (ones == Value.unwind) return ones;
            const mask = ash(th, &.{ ones, Value.fromFixnum(p) });
            if (mask == Value.unwind) return mask;
            if (write) {
                const src = if (op == .dpb) ash(th, &.{ y, Value.fromFixnum(p) }) else y;
                if (src == Value.unwind) return src;
                const changed = bitOp2(th, .xor, src, x);
                if (changed == Value.unwind) return changed;
                const bits = bitOp2(th, .@"and", changed, mask);
                if (bits == Value.unwind) return bits;
                return bitOp2(th, .xor, x, bits);
            }
            const bits = bitOp2(th, .@"and", x, mask);
            if (bits == Value.unwind or op == .mask_field) return bits;
            if (op == .ldb_test) return th.rt.boolean(bits != Value.fromFixnum(0));
            // マスク後は非負なので、ASH の負数用の除算を避けられる。
            if (p == 0 or bits == Value.fromFixnum(0)) return bits;
            if (bits.isFixnum()) return Value.fromFixnum(bits.asFixnum() >> @intCast(p));
            var m = toManaged(th, bits) orelse return Value.unwind;
            m.shiftRight(&m, @intCast(p)) catch {
                m.deinit();
                return th.outOfMemory();
            };
            return finish(th, &m);
        }
    }.f;
}

pub fn logeqv(th: *Thread, args: []const Value) Value {
    const x = bitFold(th, .xor, args);
    return if (x == Value.unwind or args.len % 2 == 1) x else lognot(th, &.{x});
}

pub fn boole(th: *Thread, args: []const Value) Value {
    const op = args[0];
    if (!op.isFixnum() or op.asFixnum() < 0 or op.asFixnum() >= 16)
        return th.typeError(op, cl(th, "UNSIGNED-BYTE"));
    const a = args[1];
    const b = args[2];
    _ = integerArg(th, a) orelse return Value.unwind;
    _ = integerArg(th, b) orelse return Value.unwind;
    const code: Runtime.Boole = @fromBackingInt(@intCast(op.asFixnum()));
    return switch (code) {
        .CLR => Value.fromFixnum(0),
        .SET => Value.fromFixnum(-1),
        .@"1" => a,
        .@"2" => b,
        .C1 => lognot(th, &.{a}),
        .C2 => lognot(th, &.{b}),
        .AND => bitOp2(th, .@"and", a, b),
        .IOR => bitOp2(th, .@"or", a, b),
        .XOR => bitOp2(th, .xor, a, b),
        .EQV => logeqv(th, args[1..]),
        inline else => |c| makeLogical(c)(th, args[1..]),
    };
}

pub fn makeLogical(comptime code: Runtime.Boole) fn (*Thread, []const Value) Value {
    return struct {
        fn f(th: *Thread, args: []const Value) Value {
            var a = args[0];
            var b = args[1];
            _ = integerArg(th, a) orelse return Value.unwind;
            _ = integerArg(th, b) orelse return Value.unwind;
            if (code == .ANDC1 or code == .ORC1) a = lognot(th, &.{a});
            if (code == .ANDC2 or code == .ORC2) b = lognot(th, &.{b});
            if (a == Value.unwind or b == Value.unwind) return Value.unwind;
            const and_op = code == .NAND or code == .ANDC1 or code == .ANDC2;
            const x = bitOp2(th, if (and_op) .@"and" else .@"or", a, b);
            if (x == Value.unwind) return x;
            return if (code == .NAND or code == .NOR) lognot(th, &.{x}) else x;
        }
    }.f;
}

pub fn logbitp(th: *Thread, args: []const Value) Value {
    const index = toNum(args[0]) orelse return th.typeError(args[0], cl(th, "UNSIGNED-BYTE"));
    if (!isInteger(index) or sign(index) < 0) return th.typeError(args[0], cl(th, "UNSIGNED-BYTE"));
    _ = integerArg(th, args[1]) orelse return Value.unwind;
    const negative = intSign(args[1]) < 0;
    if (index == .big) return th.rt.boolean(negative);
    var buf: [2]usize = undefined;
    const magnitude = intConst(args[1], &buf);
    const i: isize = @intCast(index.fix);
    // 2 の補数では、最下位の 1 より上のビットだけが絶対値と反転する。
    return th.rt.boolean(bitAt(magnitude, i) != (negative and anyBitBelow(magnitude, i)));
}

pub fn logtest(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    _ = integerArg(th, args[1]) orelse return Value.unwind;
    const bits = bitOp2(th, .@"and", args[0], args[1]);
    if (bits == Value.unwind) return bits;
    return th.rt.boolean(bits != Value.fromFixnum(0));
}

/// lognot：-x - 1
pub fn lognot(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    return intArith(th, .sub, Value.fromFixnum(-1), args[0]);
}

/// (ash 整数 数)：左へ数ビット（負なら右へ。右は floor の意味）
pub fn ash(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    const c = integerArg(th, args[1]) orelse return Value.unwind;
    if (intSign(args[0]) == 0) return args[0];
    if (c == .big) {
        if (intSign(args[1]) < 0) return Value.fromFixnum(if (intSign(args[0]) < 0) -1 else 0);
        return th.signal(.storage_condition, "ASH の結果が大きすぎます", args[1], Value.unbound);
    }
    const count = c.fix;
    if (count >= 0) {
        if (args[0].isFixnum() and count < 62) {
            const r = @as(i128, args[0].asFixnum()) << @intCast(count);
            return fromI128(th, r);
        }
        var x = toManaged(th, args[0]) orelse return Value.unwind;
        x.shiftLeft(&x, @intCast(count)) catch {
            x.deinit();
            return th.outOfMemory();
        };
        return finish(th, &x);
    }
    if (args[0].isFixnum()) {
        const sh: u6 = @intCast(@min(-count, 63));
        return Value.fromFixnum(args[0].asFixnum() >> sh);
    }
    // ビットの長さ以上の右シフトは 0 か -1（2^(-count) を作らない。Codex のレビュー P20 #6）
    if (-count >= bitLength(args[0])) return Value.fromFixnum(if (intSign(args[0]) < 0) -1 else 0);
    // bignum の右シフト：2^(-count) で floor の割り算をする
    var p = Managed.initSet(th.rt.gpa, @as(i64, 1)) catch return th.outOfMemory();
    p.shiftLeft(&p, @intCast(-count)) catch {
        p.deinit();
        return th.outOfMemory();
    };
    const pv = finish(th, &p);
    if (pv == Value.unwind) return pv;
    return (intDivMod(th, args[0], pv, .floor) orelse return Value.unwind).q;
}

/// integer-length：負なら lognot のビットの長さ
pub fn integerLength(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    var v = args[0];
    if (intSign(v) < 0) {
        v = intArith(th, .sub, Value.fromFixnum(-1), v);
        if (v == Value.unwind) return v;
    }
    if (intSign(v) == 0) return Value.fromFixnum(0);
    return Value.fromFixnum(@intCast(bitLength(v)));
}

/// logcount：負なら lognot の 1 のビットの数
pub fn logcount(th: *Thread, args: []const Value) Value {
    _ = integerArg(th, args[0]) orelse return Value.unwind;
    var v = args[0];
    if (intSign(v) < 0) {
        v = intArith(th, .sub, Value.fromFixnum(-1), v);
        if (v == Value.unwind) return v;
    }
    if (v.isFixnum()) return Value.fromFixnum(@popCount(@as(u64, @intCast(v.asFixnum()))));
    var n: i64 = 0;
    for (Runtime.bignumPtr(v).limbs()) |l| n += @popCount(l);
    return Value.fromFixnum(n);
}

test "exact comparison of integers and floats" {
    try std.testing.expectEqual(std.math.Order.eq, cmpIntFloat(1, 1.0));
    try std.testing.expectEqual(std.math.Order.lt, cmpIntFloat(1, 1.5));
    try std.testing.expectEqual(std.math.Order.gt, cmpIntFloat(2, 1.5));
    try std.testing.expectEqual(std.math.Order.gt, cmpIntFloat(-1, -1.5));
    try std.testing.expectEqual(std.math.Order.lt, cmpIntFloat(-2, -1.5));
    // 2^53 + 1 は double で表せないが、正確に比べる
    try std.testing.expectEqual(std.math.Order.gt, cmpIntFloat((1 << 53) + 1, 0x1p53));
    try std.testing.expectEqual(std.math.Order.lt, cmpIntFloat((1 << 61) - 1, 0x1p61));
}

test "round half to even" {
    try std.testing.expectEqual(@as(f64, 2), roundEven(f64, 2.5));
    try std.testing.expectEqual(@as(f64, 4), roundEven(f64, 3.5));
    try std.testing.expectEqual(@as(f64, -2), roundEven(f64, -2.5));
    try std.testing.expectEqual(@as(f64, 3), roundEven(f64, 2.6));
}

const zero = Value.fromFixnum(0);
const one = Value.fromFixnum(1);
const Pair = struct { re: Value, im: Value };

fn split(v: Value) Pair {
    if (Runtime.kindOf(v) == .complex) {
        const z = Runtime.complexPtr(v);
        return .{ .re = z.real, .im = z.imag };
    }
    return .{ .re = v, .im = zero };
}

fn combine(th: *Thread, re: Value, im: Value) Value {
    if (re == Value.unwind or im == Value.unwind) return Value.unwind;
    const a = realArg(th, re) orelse return Value.unwind;
    const b = realArg(th, im) orelse return Value.unwind;
    if (kindOf2(a, b) == .exact and im == zero) return re;
    const x = if (b == .double or (b == .single and isExact(a))) float(th, &.{ re, im }) else re;
    const y = if (a == .double or (a == .single and isExact(b))) float(th, &.{ im, re }) else im;
    if (x == Value.unwind or y == Value.unwind) return Value.unwind;
    return th.rt.makeComplex(x, y) catch th.outOfMemory();
}

pub fn complex(th: *Thread, args: []const Value) Value {
    return combine(th, args[0], if (args.len == 2) args[1] else zero);
}

pub fn realpart(th: *Thread, args: []const Value) Value {
    if (!isNumber(args[0])) return th.typeError(args[0], th.rt.syms.number);
    return split(args[0]).re;
}

pub fn imagpart(th: *Thread, args: []const Value) Value {
    const v = args[0];
    if (Runtime.kindOf(v) == .complex) return split(v).im;
    const a = numArg(th, v) orelse return Value.unwind;
    return if (isExact(a)) zero else floatResult(th, a == .double, 0);
}

pub fn conjugate(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[0]) != .complex) return realpart(th, args);
    const z = split(args[0]);
    return combine(th, z.re, negate(th, z.im));
}

fn complexEqual(th: *Thread, a: Value, b: Value) Value {
    if (!isNumber(a)) return th.typeError(a, th.rt.syms.number);
    if (!isNumber(b)) return th.typeError(b, th.rt.syms.number);
    return th.rt.boolean(numEqual(th, a, b) orelse return Value.unwind);
}

const Binary = enum { add, sub, mul, div };
fn complexOp(th: *Thread, comptime op: Binary, a: Value, b: Value) Value {
    if (a == Value.unwind or b == Value.unwind) return Value.unwind;
    if (!isNumber(a)) return th.typeError(a, th.rt.syms.number);
    if (!isNumber(b)) return th.typeError(b, th.rt.syms.number);
    const u = split(a);
    const v = split(b);
    const left = Runtime.kindOf(a) == .complex;
    const right = Runtime.kindOf(b) == .complex;
    switch (op) {
        .add => return combine(th, add2(th, u.re, v.re), add2(th, u.im, v.im)),
        .sub => return combine(th, sub2(th, u.re, v.re), sub2(th, u.im, v.im)),
        .mul => {
            if (!left) return combine(th, mul2(th, a, v.re), mul2(th, a, v.im));
            if (!right) return combine(th, mul2(th, u.re, b), mul2(th, u.im, b));
            return combine(th, sub2(th, mul2(th, u.re, v.re), mul2(th, u.im, v.im)), add2(th, mul2(th, u.re, v.im), mul2(th, u.im, v.re)));
        },
        .div => {
            if (!right) {
                if (sign(toNum(b).?) == 0) {
                    if (kindOf2(toNum(u.re).?, toNum(b).?) != .exact and sign(toNum(u.re).?) == 0)
                        return th.signal(.floating_point_invalid_operation, "0.0 を 0.0 で割りました", Value.unbound, Value.unbound);
                    return divisionByZeroOp(th, "/", a, b);
                }
                return combine(th, div2(th, u.re, b), div2(th, u.im, b));
            }
            if (kindOf2(toNum(u.re).?, toNum(v.re).?) != .exact) {
                const x = cart(th, a) orelse return Value.unwind;
                const y = cart(th, b) orelse return Value.unwind;
                if (y.x == 0 and y.y == 0) return th.signal(.floating_point_invalid_operation, "複素数の除数がゼロです", Value.unbound, Value.unbound);
                return if (x.d or y.d) emit(th, true, x.quot(f64, y)) else emit(th, false, x.quot(f32, y));
            }
            const den = add2(th, mul2(th, v.re, v.re), mul2(th, v.im, v.im));
            const re = add2(th, mul2(th, u.re, v.re), mul2(th, u.im, v.im));
            const im = sub2(th, mul2(th, u.im, v.re), mul2(th, u.re, v.im));
            return combine(th, div2(th, re, den), div2(th, im, den));
        },
    }
}

pub fn signum(th: *Thread, args: []const Value) Value {
    const v = args[0];
    if (toNum(v)) |r| {
        const s = sign(r);
        if (s == 0) return v;
        return if (isExact(r)) Value.fromFixnum(s) else floatResult(th, r == .double, @floatFromInt(s));
    }
    const z = cart(th, v) orelse return Value.unwind;
    if (z.x == 0 and z.y == 0) return v;
    const h = z.mag();
    if (h > (if (z.d) std.math.floatMax(f64) else @as(f64, std.math.floatMax(f32)))) {
        const scale = @max(@abs(z.x), @abs(z.y));
        const u = xy(z.x / scale, z.y / scale);
        const m = u.mag();
        return emit(th, z.d, xy(u.x / m, u.y / m));
    }
    return div2(th, v, floatResult(th, z.d, h));
}

pub fn phase(th: *Thread, args: []const Value) Value {
    const z = cart(th, args[0]) orelse return Value.unwind;
    return floatResult(th, z.d, z.angle());
}

pub fn cis(th: *Thread, args: []const Value) Value {
    const r = realArg(th, args[0]) orelse return Value.unwind;
    const f = toF64(th, r) orelse return Value.unwind;
    return emit(th, r == .double, xy(@cos(f), @sin(f)));
}

const Cart = struct {
    x: f64,
    y: f64,
    d: bool = false,

    fn mag(z: Cart) f64 {
        return std.math.hypot(z.x, z.y);
    }
    fn logMagnitude(z: Cart) f64 {
        const m = @max(@abs(z.x), @abs(z.y));
        if (m > std.math.floatMax(f64) / 2 or m < std.math.floatMin(f64)) {
            const t = @min(@abs(z.x), @abs(z.y)) / m;
            return @log(m) + 0.5 * std.math.log1p(t * t);
        }
        if (m >= 0.5 and m <= 1.25) {
            const t = @min(@abs(z.x), @abs(z.y));
            return 0.5 * std.math.log1p((m - 1) * (m + 1) + t * t);
        }
        return @log(z.mag());
    }
    fn angle(z: Cart) f64 {
        return std.math.atan2(z.y, z.x);
    }
    fn quot(a: Cart, comptime F: type, b: Cart) Cart {
        // Smith 法で比の絶対値を 1 以下に抑え、ゼロの符号を保つ。
        const scale: f64 = if (@max(@abs(b.x), @abs(b.y), @abs(a.x), @abs(a.y)) > std.math.floatMax(F) / 2) 0.5 else 1;
        const x: F = @floatCast(a.x * scale);
        const y: F = @floatCast(a.y * scale);
        const c: F = @floatCast(b.x * scale);
        const d: F = @floatCast(b.y * scale);
        if (@abs(c) > @abs(d)) {
            const t = d / c;
            const den = c + d * t;
            return xy((x + y * t) / den, (y - x * t) / den);
        }
        const t = c / d;
        const den = d + c * t;
        return xy((x * t + y) / den, (y * t - x) / den);
    }
    fn root(z: Cart) Cart {
        if (z.x == 0 and z.y == 0) return xy(0, z.y);
        const scale = @max(@abs(z.x), @abs(z.y));
        const u = @sqrt(scale) * @sqrt(0.5 * (std.math.hypot(z.x / scale, z.y / scale) + @abs(z.x) / scale));
        return if (z.x < 0) xy(@abs(z.y) / (2 * u), signed(u, z.y)) else xy(u, z.y / (2 * u));
    }
    fn hyperTan(z: Cart) Cart {
        const t = std.math.tanh(z.x);
        const c = @cos(z.y);
        const s = @sin(z.y);
        const h = c * c + t * t * s * s;
        const sech = 1 / std.math.cosh(z.x);
        return xy(t / h, s * c * sech * sech / h);
    }
    fn invTanH(z: Cart) Cart {
        const x = @abs(z.x);
        const y = @abs(z.y);
        if (x == 1 and y < 4 / @sqrt(std.math.floatMax(f64))) {
            // 極では実部が発散する。逆数を二乗しても倍精度の範囲を超えないようにする。
            const radius = 4 / @sqrt(std.math.floatMax(f64)) + y;
            return xy(signed(0.5 * @log(2 / radius), z.x), signed(std.math.pi / 4.0, z.y));
        }
        const h = std.math.hypot(1 - x, y);
        const r = if (h < 1e-150) 0.5 * (@log(std.math.hypot(1 + x, y)) - @log(h)) else 0.25 * std.math.log1p(4 * (x / h) / h);
        return xy(signed(r, z.x), 0.5 * std.math.atan2(2 * z.y, (1 - x) * (1 + x) - y * y));
    }
    // +1 と -1 を焦点とする楕円座標。
    fn inverse(z: Cart, op: Unary) Cart {
        const x = if (op == .asinh) z.y else z.x;
        const y = if (op == .asinh) -z.x else z.y;
        // u と v の共役の積の虚部から双曲線正弦を、u と v の積の実部から倍率を掛けた正弦を求める。
        const u = xy(1 + x, y).root();
        const v = xy(1 - x, -y).root();
        const sine = @abs(u.x * v.x - u.y * v.y);
        const h = std.math.asinh(@abs(u.y * v.x - u.x * v.y));
        const arc = std.math.atan2(x, sine);
        const complement = std.math.atan2(sine, x);
        const im = if (y == 0) -signed(h, x) else signed(h, y);
        switch (op) {
            .asin => return xy(arc, if (h == 0) 0 else im),
            .acos => return xy(complement, if (h == 0) 0 else -im),
            .asinh => return xy(if (h == 0) 0 else -im, arc),
            .acosh => return xy(if (x < -1 and y == 0 and std.math.signbit(y)) -h else h, signed(complement, y)),
            else => unreachable,
        }
    }
};

fn signed(x: f64, y: f64) f64 {
    return if (std.math.signbit(y)) -@abs(x) else @abs(x);
}
fn xy(x: f64, y: f64) Cart {
    return .{ .x = x, .y = y };
}
fn cart(th: *Thread, v: Value) ?Cart {
    const z = split(v);
    const r = numArg(th, z.re) orelse return null;
    return .{ .x = toF64(th, r) orelse return null, .y = toF64(th, toNum(z.im).?) orelse return null, .d = r == .double };
}
fn emit(th: *Thread, d: bool, z: Cart) Value {
    const re = floatResult(th, d, z.x);
    if (re == Value.unwind) return re;
    const im = floatResult(th, d, z.y);
    if (im == Value.unwind) return im;
    return th.rt.makeComplex(re, im) catch th.outOfMemory();
}
fn polar(r: f64, a: f64) Cart {
    return xy(r * @cos(a), r * @sin(a));
}

fn power(th: *Thread, args: []const Value) Value {
    if (Runtime.kindOf(args[1]) == .bignum and isExact(toNum(split(args[0]).re).?)) {
        const z = split(args[0]);
        if (z.re == zero and (z.im == one or z.im == Value.fromFixnum(-1))) {
            const e: i64 = @intCast(Runtime.bignumConst(args[1]).limbs[0] & 3);
            return exactPow(th, args[0], @intCast(if (intSign(args[1]) < 0) @mod(-e, 4) else e));
        }
        return th.signal(.storage_condition, "EXPT の結果が大きすぎます", args[1], Value.unbound);
    }
    if (args[1].isFixnum() and isExact(toNum(split(args[0]).re).?)) {
        const e = args[1].asFixnum();
        const p = exactPow(th, args[0], @abs(e));
        return if (e < 0) div2(th, one, p) else p;
    }
    const a = cart(th, args[0]) orelse return Value.unwind;
    const b = cart(th, args[1]) orelse return Value.unwind;
    const r = a.mag();
    if (b.x == 0 and b.y == 0) return emit(th, a.d or b.d, xy(1, 0));
    if (r == 0 and b.x <= 0) return divisionByZeroOp(th, "EXPT", args[0], args[1]);
    if (Runtime.kindOf(args[0]) == .complex and toNum(args[1]) != null and isExact(toNum(args[1]).?)) {
        const magnitude = abs(th, args[0..1]);
        if (magnitude == Value.unwind) return magnitude;
        const radius = expt(th, &.{ magnitude, args[1] });
        if (radius == Value.unwind) return radius;
        const angle = mul2(th, phase(th, args[0..1]), args[1]);
        if (angle == Value.unwind) return angle;
        return mul2(th, radius, cis(th, &.{angle}));
    }
    if (r == 0) return mul2(th, args[0], args[1]);
    if (Runtime.kindOf(args[0]) == .complex or Runtime.kindOf(args[1]) == .complex) {
        const base = if (b.d and !a.d) emit(th, true, a) else args[0];
        if (base == Value.unwind) return base;
        const l = log(th, &.{base});
        if (l == Value.unwind) return l;
        const product = mul2(th, args[1], l);
        if (product == Value.unwind) return product;
        return exp(th, &.{product});
    }
    return emit(th, a.d or b.d, polar(std.math.pow(f64, r, b.x), b.x * a.angle()));
}

const Unary = enum { sqrt, exp, log, sin, cos, tan, asin, acos, atan, sinh, cosh, tanh, asinh, acosh, atanh };

// 各実数の因子は、対応する CL の演算と同じ精度で求める。
fn circular(comptime F: type, op: Unary, a: F, b: F) Cart {
    const hyper = op == .sinh or op == .cosh or op == .exp;
    const t: f64 = if (hyper) b else a;
    const h: f64 = if (hyper) a else b;
    const c: F = @floatCast(@cos(t));
    const s: F = @floatCast(@sin(t));
    if (op == .exp) {
        const radius: F = @floatCast(@exp(@as(f64, a)));
        return xy(radius * c, radius * s);
    }
    const ch: F = @floatCast(std.math.cosh(h));
    const sh: F = @floatCast(std.math.sinh(h));
    return switch (op) {
        .sin => xy(s * ch, c * sh),
        .cos => xy(c * ch, -s * sh),
        .sinh => xy(sh * c, ch * s),
        .cosh => xy(ch * c, sh * s),
        else => unreachable,
    };
}

fn transcend(th: *Thread, v: Value, op: Unary) Value {
    const z = cart(th, v) orelse return Value.unwind;
    const x = z.x;
    const y = z.y;
    if (op == .log and x == 0 and y == 0) return divisionByZero(th);
    if (op == .atanh and @abs(x) == 1 and Runtime.kindOf(v) != .complex) {
        const inf = signed(std.math.inf(f64), x);
        return if (z.d) th.rt.makeDouble(inf) catch th.outOfMemory() else Value.fromSingle(@floatCast(inf));
    }
    if (Runtime.kindOf(v) != .complex) {
        const f: ?f64 = switch (op) {
            .sinh => std.math.sinh(x),
            .cosh => std.math.cosh(x),
            .tanh => std.math.tanh(x),
            .asinh => std.math.asinh(x),
            .acosh => if (x >= 1) std.math.acosh(x) else null,
            .atanh => if (@abs(x) < 1) std.math.atanh(x) else null,
            else => null,
        };
        if (f) |a| return floatResult(th, z.d, a);
    }
    return emit(th, z.d, switch (op) {
        .sqrt => z.root(),
        .log => xy(z.logMagnitude(), z.angle()),
        .exp, .sin, .cos, .sinh, .cosh => if (z.d) circular(f64, op, x, y) else circular(f32, op, @floatCast(x), @floatCast(y)),
        .tanh => z.hyperTan(),
        .atanh => z.invTanH(),
        .tan, .atan => blk: {
            const w = xy(-y, x);
            const u = if (op == .tan) w.hyperTan() else w.invTanH();
            break :blk xy(u.y, -u.x);
        },
        .asin, .acos, .asinh, .acosh => z.inverse(op),
    });
}
pub fn sinh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .sinh);
}
pub fn cosh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .cosh);
}
pub fn tanh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .tanh);
}
pub fn asinh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .asinh);
}
pub fn acosh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .acosh);
}
pub fn atanh(th: *Thread, args: []const Value) Value {
    return transcend(th, args[0], .atanh);
}

// 丸めると元の値になる開区間 (2m-1, 2m+1) / 2^(1-e) の両端を連分数に展開する。
pub fn rationalize(th: *Thread, args: []const Value) Value {
    const a = realArg(th, args[0]) orelse return Value.unwind;
    if (isExact(a)) return args[0];
    const f = toF64(th, a) orelse return Value.unwind;
    if (!std.math.isFinite(f)) return floatToRational(th, f);
    if (f == 0) return zero;
    const e = @max(std.math.frexp(@abs(f)).exponent - @as(i32, if (a == .double) 53 else 24), @as(i32, if (a == .double) -1074 else -149));
    if (e >= 0) return floatToRational(th, f);
    const m: i64 = @intFromFloat(std.math.ldexp(@abs(f), 1 - e));
    const den = exactPow(th, Value.fromFixnum(2), @intCast(1 - e));
    if (den == Value.unwind) return den;
    var l = Parts{ .num = Value.fromFixnum(m - 1), .den = den };
    var r = Parts{ .num = Value.fromFixnum(m + 1), .den = den };
    var p0 = zero;
    var p1 = one;
    var q0 = one;
    var q1 = zero;
    while (true) {
        const qr = intDivMod(th, l.num, l.den, .floor) orelse return Value.unwind;
        const next = add2(th, qr.q, one);
        const bound = mul2(th, next, r.den);
        if (bound == Value.unwind) return Value.unwind;
        const done = intOrder(bound, r.num) == .lt;
        const k = if (done) next else qr.q;
        const num = add2(th, mul2(th, k, p1), p0);
        const den2 = add2(th, mul2(th, k, q1), q0);
        if (num == Value.unwind or den2 == Value.unwind) return Value.unwind;
        if (done) return div2(th, if (f < 0) negate(th, num) else num, den2);
        p0 = p1;
        p1 = num;
        q0 = q1;
        q1 = den2;
        const rest = sub2(th, r.num, mul2(th, k, r.den));
        if (rest == Value.unwind) return rest;
        const old = l;
        l = .{ .num = r.den, .den = rest };
        r = .{ .num = old.den, .den = qr.r };
    }
}

fn defaultState(th: *Thread) Value {
    return th.rt.symbolPtr(cl(th, "*RANDOM-STATE*")).value;
}
pub fn randomStateP(th: *Thread, args: []const Value) Value {
    return th.rt.boolean(Runtime.kindOf(args[0]) == .random_state);
}
pub fn makeRandomState(th: *Thread, args: []const Value) Value {
    const v = if (args.len == 0 or args[0] == Value.nil) defaultState(th) else args[0];
    var words: [4]u64 = undefined;
    if (v == th.rt.t and args.len == 1 and args[0] == th.rt.t) {
        const io = th.rt.io orelse return th.signal(.simple_error, "OS の乱数生成機能を利用できません", v, Value.unbound);
        while (true) {
            io.randomSecure(std.mem.asBytes(&words)) catch return th.signal(.simple_error, "OS から乱数を取得できませんでした", v, Value.unbound);
            if (!std.mem.allEqual(u64, &words, 0)) break;
        }
    } else {
        if (Runtime.kindOf(v) != .random_state) return th.typeError(v, cl(th, "RANDOM-STATE"));
        words = Runtime.statePtr(v).words;
    }
    return th.rt.makeRandomState(words) catch th.outOfMemory();
}

fn randomFloat(comptime F: type, rng: std.Random, limit: F) F {
    const U = if (F == f32) u32 else u64;
    const f = rng.float(F) * limit;
    return if (f < limit) f else @bitCast(@as(U, @bitCast(limit)) - 1);
}

pub fn random(th: *Thread, args: []const Value) Value {
    const v = if (args.len == 2) args[1] else defaultState(th);
    if (Runtime.kindOf(v) != .random_state) return th.typeError(v, cl(th, "RANDOM-STATE"));
    const state = Runtime.statePtr(v);
    var gen = std.Random.Xoshiro256{ .s = state.words };
    defer state.words = gen.s;
    const rng = gen.random();
    const limit = args[0];
    if (limit.isFixnum() and limit.asFixnum() > 0)
        return Value.fromFixnum(@intCast(rng.uintLessThan(u64, @intCast(limit.asFixnum()))));
    if (toNum(limit)) |a| {
        if (sign(a) > 0) switch (a) {
            .single => |f| return single(th, randomFloat(f32, rng, f)),
            .double => |f| return double(th, randomFloat(f64, rng, f)),
            .big => {
                const upper = Runtime.bignumConst(limit);
                const limbs = th.rt.gpa.alloc(usize, upper.limbs.len) catch return th.outOfMemory();
                defer th.rt.gpa.free(limbs);
                const mask = @as(usize, std.math.maxInt(usize)) >> @as(u6, @intCast(@clz(upper.limbs[limbs.len - 1])));
                while (true) {
                    rng.bytes(std.mem.sliceAsBytes(limbs));
                    limbs[limbs.len - 1] &= mask;
                    var len = limbs.len;
                    while (len > 1 and limbs[len - 1] == 0) len -= 1;
                    const c = big.Const{ .limbs = limbs[0..len], .positive = true };
                    if (c.order(upper) == .lt) return th.rt.makeInteger(c) catch th.outOfMemory();
                }
            },
            else => {},
        };
    }
    const list = @import("lists.zig").list;
    const low = list(th, &.{Value.fromSingle(0)});
    const floats = list(th, &.{ cl(th, "FLOAT"), low });
    const ints = list(th, &.{ cl(th, "INTEGER"), one });
    return th.typeError(limit, list(th, &.{ cl(th, "OR"), floats, ints }));
}

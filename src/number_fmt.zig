//! Zero-allocation TOML number formatter writing directly to `dst: [*]u8`.
//!
//! - `writeI64` / `writeU64`: fast 32-bit chunk formatting with `DIGIT_PAIRS`.
//! - `writeTomlFloat`: exact shortest round-trip Schubfach formatter emitting
//!   TOML 1.0.0 float literals (`inf`, `-inf`, `nan`, `-0.0`, and `.0` suffix on
//!   integral floats so TOML preserves float typing on round-trip).
//! - `writeJsNumber`: JS/ECMA-style numeric formatting for `JSValue` bridge
//!   (`8080` instead of `8080.0`, while keeping `inf`/`-inf`/`nan` valid TOML).

const std = @import("std");
const tables = @import("pow10_tables.zig");

pub const MAX_NUMBER_BYTES: usize = 40;

const DIGIT_PAIRS: [200]u8 = blk: {
    var t: [200]u8 = undefined;
    for (0..100) |i| {
        t[i * 2] = '0' + @as(u8, @intCast(i / 10));
        t[i * 2 + 1] = '0' + @as(u8, @intCast(i % 10));
    }
    break :blk t;
};

inline fn writeU32Max4(dst_in: [*]u8, v: u32) [*]u8 {
    var dst = dst_in;
    if (v < 100) {
        if (v < 10) {
            dst[0] = '0' + @as(u8, @intCast(v));
            return dst + 1;
        }
        const idx = @as(usize, v) * 2;
        dst[0] = DIGIT_PAIRS[idx];
        dst[1] = DIGIT_PAIRS[idx + 1];
        return dst + 2;
    }
    const hi = v / 100;
    const lo = v - hi * 100;
    if (hi < 10) {
        dst[0] = '0' + @as(u8, @intCast(hi));
        dst += 1;
    } else {
        const h_idx = @as(usize, hi) * 2;
        dst[0] = DIGIT_PAIRS[h_idx];
        dst[1] = DIGIT_PAIRS[h_idx + 1];
        dst += 2;
    }
    const l_idx = @as(usize, lo) * 2;
    dst[0] = DIGIT_PAIRS[l_idx];
    dst[1] = DIGIT_PAIRS[l_idx + 1];
    return dst + 2;
}

inline fn writeU32Max8(dst_in: [*]u8, v: u32) [*]u8 {
    if (v < 10_000) return writeU32Max4(dst_in, v);
    const top = v / 10_000;
    const bot = v - top * 10_000;
    const dst = writeU32Max4(dst_in, top);
    const b_hi = bot / 100;
    const b_lo = bot - b_hi * 100;
    const bh_idx = @as(usize, b_hi) * 2;
    const bl_idx = @as(usize, b_lo) * 2;
    dst[0] = DIGIT_PAIRS[bh_idx];
    dst[1] = DIGIT_PAIRS[bh_idx + 1];
    dst[2] = DIGIT_PAIRS[bl_idx];
    dst[3] = DIGIT_PAIRS[bl_idx + 1];
    return dst + 4;
}

inline fn writeU32Pad8(dst: [*]u8, v: u32) [*]u8 {
    const hi = v / 10_000;
    const lo = v - hi * 10_000;
    const a = hi / 100;
    const b = hi - a * 100;
    const c = lo / 100;
    const d = lo - c * 100;
    dst[0] = DIGIT_PAIRS[@as(usize, a) * 2];
    dst[1] = DIGIT_PAIRS[@as(usize, a) * 2 + 1];
    dst[2] = DIGIT_PAIRS[@as(usize, b) * 2];
    dst[3] = DIGIT_PAIRS[@as(usize, b) * 2 + 1];
    dst[4] = DIGIT_PAIRS[@as(usize, c) * 2];
    dst[5] = DIGIT_PAIRS[@as(usize, c) * 2 + 1];
    dst[6] = DIGIT_PAIRS[@as(usize, d) * 2];
    dst[7] = DIGIT_PAIRS[@as(usize, d) * 2 + 1];
    return dst + 8;
}

pub inline fn writeU64(dst_in: [*]u8, value: u64) [*]u8 {
    if (value < 100_000_000) {
        return writeU32Max8(dst_in, @intCast(value));
    }
    if (value < 10_000_000_000_000_000) {
        const hi: u32 = @intCast(value / 100_000_000);
        const lo: u32 = @intCast(value - @as(u64, hi) * 100_000_000);
        const mid = writeU32Max8(dst_in, hi);
        return writeU32Pad8(mid, lo);
    }
    const top: u32 = @intCast(value / 10_000_000_000_000_000);
    const rem = value - @as(u64, top) * 10_000_000_000_000_000;
    const mid_v: u32 = @intCast(rem / 100_000_000);
    const lo_v: u32 = @intCast(rem - @as(u64, mid_v) * 100_000_000);
    const p1 = writeU32Max8(dst_in, top);
    const p2 = writeU32Pad8(p1, mid_v);
    return writeU32Pad8(p2, lo_v);
}

pub inline fn writeI64(dst_in: [*]u8, value: i64) [*]u8 {
    if (value < 0) {
        dst_in[0] = '-';
        const mag: u64 = @as(u64, 0) -% @as(u64, @bitCast(value));
        return writeU64(dst_in + 1, mag);
    }
    return writeU64(dst_in, @intCast(value));
}

/// Write a TOML 1.0.0 float literal (always preserves float typing: appends
/// `.0` when fixed-point output is integral, preserves `-0.0`, emits
/// `inf`/`-inf`/`nan`).
pub inline fn writeTomlFloat(dst_in: [*]u8, val: f64) [*]u8 {
    return writeFloatImpl(dst_in, val, true);
}

/// Write a JSValue number in TOML syntax (`8080` for integers, `3.14` for
/// fractions, `inf`/`-inf`/`nan` for special floats).
pub inline fn writeJsNumber(dst_in: [*]u8, val: f64) [*]u8 {
    return writeFloatImpl(dst_in, val, false);
}

inline fn writeFloatImpl(dst_in: [*]u8, val: f64, comptime force_decimal: bool) [*]u8 {
    const raw: u64 = @bitCast(val);
    const exp_bits: u32 = @intCast((raw >> 52) & 0x7FF);
    const man_bits: u64 = raw & ((@as(u64, 1) << 52) - 1);
    if (exp_bits == 0x7FF) {
        if (man_bits != 0) {
            dst_in[0..3].* = "nan".*;
            return dst_in + 3;
        }
        if ((raw >> 63) != 0) {
            dst_in[0..4].* = "-inf".*;
            return dst_in + 4;
        }
        dst_in[0..3].* = "inf".*;
        return dst_in + 3;
    }
    const abs_bits = raw & 0x7FFF_FFFF_FFFF_FFFF;
    if (abs_bits == 0) {
        if (force_decimal) {
            if ((raw >> 63) != 0) {
                dst_in[0..4].* = "-0.0".*;
                return dst_in + 4;
            }
            dst_in[0..3].* = "0.0".*;
            return dst_in + 3;
        }
        dst_in[0] = '0';
        return dst_in + 1;
    }

    if (exp_bits >= 1023 and exp_bits <= 1075) {
        const frac_bits: u6 = @intCast(1075 - exp_bits);
        const frac_mask: u64 = (@as(u64, 1) << frac_bits) - 1;
        if ((raw & frac_mask) == 0) {
            var dst = dst_in;
            if ((raw >> 63) != 0) {
                dst[0] = '-';
                dst += 1;
            }
            const mag: u64 = ((@as(u64, 1) << 52) | man_bits) >> frac_bits;
            dst = writeU64(dst, mag);
            if (force_decimal) {
                dst[0] = '.';
                dst[1] = '0';
                dst += 2;
            }
            return dst;
        }
    }

    return writeF64Slow(dst_in, raw, exp_bits, force_decimal);
}

const Decimal = struct {
    digits: u64,
    exp10: i32,
};

inline fn floorLog2Pow10(k: i32) i32 {
    return @intCast((@as(i64, k) * 1741647) >> 19);
}

inline fn mulRop(g1: u64, g0: u64, u_sh: u64) u64 {
    const p0: u128 = @as(u128, g0) * @as(u128, u_sh);
    const p1: u128 = @as(u128, g1) * @as(u128, u_sh) + (p0 >> 64);
    const hi: u64 = @truncate(p1 >> 63);
    const sticky: u64 = @intFromBool((p1 & ((@as(u128, 1) << 63) - 1)) != 0);
    return hi | sticky;
}

inline fn schubfachDecimal(exp_bits: u32, man_bits: u64) Decimal {
    var c: u64 = undefined;
    var q: i32 = undefined;
    var out_boundary = false;

    if (exp_bits != 0) {
        c = (@as(u64, 1) << 52) | man_bits;
        q = @as(i32, @intCast(exp_bits)) - 1075;
        out_boundary = (man_bits == 0 and exp_bits > 1);
    } else {
        c = man_bits;
        q = -1074;
    }

    const cb: u64 = c << 2;
    const cb_l: u64 = cb - (if (out_boundary) @as(u64, 1) else @as(u64, 2));
    const cb_r: u64 = cb + 2;
    const even: bool = (c & 1) == 0;

    const k: i32 = if (out_boundary)
        @intCast((@as(i64, q) * 1262611 - 524031) >> 22)
    else
        @intCast((@as(i64, q) * 1262611) >> 22);

    const neg_k: i32 = -k;
    const r_neg_k: i32 = floorLog2Pow10(neg_k);
    const sh: u6 = @intCast(q + r_neg_k);

    const g = tables.schubfach_g[@intCast(neg_k - tables.SCHUBFACH_MIN_K)];
    const vb = mulRop(g.hi, g.lo, cb << sh);
    const vbl = mulRop(g.hi, g.lo, cb_l << sh);
    const vbr = mulRop(g.hi, g.lo, cb_r << sh);

    const lower = vbl + @intFromBool(!even);
    const upper = vbr - @intFromBool(!even);

    const s = vb >> 2;
    if (s >= 100) {
        const s_div10 = s / 10;
        const sp10 = s_div10 * 10;
        const upin = lower <= (sp10 << 2);
        const wpin = ((sp10 + 10) << 2) <= upper;
        if (upin != wpin) {
            return .{ .digits = s_div10 + @intFromBool(!upin), .exp10 = k + 1 };
        }
    }

    const u = s;
    const w = s + 1;
    const upin = lower <= (u << 2);
    const wpin = (w << 2) <= upper;
    if (upin != wpin) {
        return .{ .digits = if (upin) u else w, .exp10 = k };
    }

    const cmp: i128 = @as(i128, vb) - @as(i128, (u + w) << 1);
    return .{ .digits = if (cmp < 0 or (cmp == 0 and (u & 1) == 0)) u else w, .exp10 = k };
}

noinline fn writeF64Slow(dst_in: [*]u8, raw: u64, exp_bits: u32, comptime force_decimal: bool) [*]u8 {
    var dst = dst_in;
    if ((raw >> 63) != 0) {
        dst[0] = '-';
        dst += 1;
    }
    const dec = schubfachDecimal(exp_bits, raw & ((@as(u64, 1) << 52) - 1));

    var d_buf: [32]u8 = undefined;
    const d_end = writeU64(&d_buf, dec.digits);
    const orig_n: usize = @intFromPtr(d_end) - @intFromPtr(&d_buf);
    const dec_exp: i32 = dec.exp10 + @as(i32, @intCast(orig_n));

    var n = orig_n;
    while (n > 1 and d_buf[n - 1] == '0') : (n -= 1) {}

    if (dec_exp >= 1 and dec_exp <= 21) {
        const de: usize = @intCast(dec_exp);
        if (n <= de) {
            dst[0..16].* = d_buf[0..16].*;
            if (n > 16) dst[16] = d_buf[16];
            dst += n;
            const zeros = de - n;
            if (zeros > 0) {
                @memset(dst[0..zeros], '0');
                dst += zeros;
            }
            if (force_decimal) {
                dst[0] = '.';
                dst[1] = '0';
                dst += 2;
            }
            return dst;
        }
        dst[0..16].* = d_buf[0..16].*;
        dst[de] = '.';
        dst[de + 1 ..][0..16].* = d_buf[de..][0..16].*;
        return dst + n + 1;
    }

    if (dec_exp <= 0 and dec_exp > -6) {
        dst[0] = '0';
        dst[1] = '.';
        dst += 2;
        const zeros: usize = @intCast(-dec_exp);
        if (zeros > 0) {
            @memset(dst[0..zeros], '0');
            dst += zeros;
        }
        dst[0..16].* = d_buf[0..16].*;
        if (n > 16) dst[16] = d_buf[16];
        return dst + n;
    }

    dst[0] = d_buf[0];
    dst += 1;
    if (n > 1) {
        dst[0] = '.';
        dst += 1;
        dst[0..16].* = d_buf[1..17].*;
        dst += n - 1;
    }
    dst[0] = 'e';
    const sci_exp = dec_exp - 1;
    if (sci_exp >= 0) {
        dst[1] = '+';
        return writeU32Max4(dst + 2, @intCast(sci_exp));
    } else {
        dst[1] = '-';
        return writeU32Max4(dst + 2, @intCast(-sci_exp));
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn fmtToml(buf: *[MAX_NUMBER_BYTES]u8, v: f64) []const u8 {
    const end = writeTomlFloat(buf, v);
    return buf[0 .. @intFromPtr(end) - @intFromPtr(buf)];
}

test "number_fmt: TOML floats preserve float typing and special values" {
    var buf: [MAX_NUMBER_BYTES]u8 = undefined;
    try testing.expectEqualStrings("0.0", fmtToml(&buf, 0.0));
    try testing.expectEqualStrings("-0.0", fmtToml(&buf, -0.0));
    try testing.expectEqualStrings("42.0", fmtToml(&buf, 42.0));
    try testing.expectEqualStrings("3.14", fmtToml(&buf, 3.14));
    try testing.expectEqualStrings("inf", fmtToml(&buf, std.math.inf(f64)));
    try testing.expectEqualStrings("-inf", fmtToml(&buf, -std.math.inf(f64)));
    try testing.expectEqualStrings("nan", fmtToml(&buf, std.math.nan(f64)));
}

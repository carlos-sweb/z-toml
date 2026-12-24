//! Single-pass, zero-allocation TOML 1.0.0 strict number parser.
//!
//! Enforces every TOML 1.0.0 numeric rule:
//! - Exact signed 64-bit decimal integers (`-2^63 .. 2^63 - 1`), optional `+`/`-`,
//!   no leading zeros (`01`, `+01`, `-01` rejected), underscores strictly between
//!   digits (`1_000`, never `_1`, `1_`, `1__2`).
//! - Prefixed integers `0x` / `0o` / `0b`: lowercase prefix only, NO `+`/`-`
//!   sign, underscores strictly between valid base digits, leading zeros allowed
//!   (`0x00987`), must fit in `i64` (`0 .. 2^63 - 1`).
//! - Floats: optional `+`/`-`, no leading zeros in integer part, decimal point
//!   must have digit on both sides (no `1.`, `.5`, `1_.2`, `1._2`), exponent
//!   `e`/`E` with optional `+`/`-` and digits (leading zeros allowed in exponent),
//!   plus exact lowercase `inf`, `+inf`, `-inf`, `nan`, `+nan`, `-nan`.
//! - Fast-path `POW10_EXACT` + Eisel-Lemire 128-bit float conversion, with
//!   stack-buffered `std.fmt.parseFloat` fallback (zero heap allocations).

const std = @import("std");
const tables = @import("pow10_tables.zig");
const simd = @import("simd.zig");

pub const ParsedNumber = union(enum) {
    int: i64,
    float: f64,
};

pub const NumberError = error{InvalidNumber};

const POW10_EXACT = [23]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
    1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

inline fn isDigit(c: u8) bool {
    return (c -% '0') < 10;
}

/// Parse an exact TOML 1.0.0 number slice (caller already bounded by delimiters).
pub fn parseSlice(raw: []const u8) NumberError!ParsedNumber {
    if (raw.len == 0) return error.InvalidNumber;

    // Special float literals: inf / nan (exact lowercase only).
    if (raw.len == 3) {
        if (std.mem.eql(u8, raw, "inf")) return .{ .float = std.math.inf(f64) };
        if (std.mem.eql(u8, raw, "nan")) return .{ .float = std.math.nan(f64) };
    } else if (raw.len == 4 and (raw[0] == '+' or raw[0] == '-')) {
        if (std.mem.eql(u8, raw[1..], "inf")) {
            return .{ .float = if (raw[0] == '-') -std.math.inf(f64) else std.math.inf(f64) };
        }
        if (std.mem.eql(u8, raw[1..], "nan")) {
            return .{ .float = if (raw[0] == '-') -std.math.nan(f64) else std.math.nan(f64) };
        }
    }

    // Prefixed integers: 0x / 0o / 0b (NO sign allowed in TOML 1.0.0).
    if (raw.len >= 2 and raw[0] == '0' and (raw[1] == 'x' or raw[1] == 'o' or raw[1] == 'b')) {
        return parsePrefixedInt(raw);
    }

    return parseDecimal(raw);
}

fn parsePrefixedInt(raw: []const u8) NumberError!ParsedNumber {
    if (raw.len < 3) return error.InvalidNumber;
    const base_kind = raw[1];
    const body = raw[2..];
    if (body[0] == '_' or body[body.len - 1] == '_') return error.InvalidNumber;

    const max_i64: u64 = @intCast(std.math.maxInt(i64));
    var val: u64 = 0;
    var prev_us = false;

    switch (base_kind) {
        'x' => {
            for (body) |c| {
                if (c == '_') {
                    if (prev_us) return error.InvalidNumber;
                    prev_us = true;
                    continue;
                }
                prev_us = false;
                const d = simd.hex_val[c];
                if (d == 0xFF) return error.InvalidNumber;
                if (val > (max_i64 - d) >> 4) return error.InvalidNumber;
                val = (val << 4) | d;
            }
        },
        'o' => {
            for (body) |c| {
                if (c == '_') {
                    if (prev_us) return error.InvalidNumber;
                    prev_us = true;
                    continue;
                }
                prev_us = false;
                if (c < '0' or c > '7') return error.InvalidNumber;
                const d: u64 = c - '0';
                if (val > (max_i64 - d) >> 3) return error.InvalidNumber;
                val = (val << 3) | d;
            }
        },
        'b' => {
            for (body) |c| {
                if (c == '_') {
                    if (prev_us) return error.InvalidNumber;
                    prev_us = true;
                    continue;
                }
                prev_us = false;
                if (c != '0' and c != '1') return error.InvalidNumber;
                const d: u64 = c - '0';
                if (val > (max_i64 - d) >> 1) return error.InvalidNumber;
                val = (val << 1) | d;
            }
        },
        else => return error.InvalidNumber,
    }

    return .{ .int = @intCast(val) };
}

fn parseDecimal(raw: []const u8) NumberError!ParsedNumber {
    var p: usize = 0;
    var neg = false;
    if (raw[p] == '-') {
        neg = true;
        p += 1;
    } else if (raw[p] == '+') {
        p += 1;
    }
    if (p >= raw.len) return error.InvalidNumber;

    const first = raw[p];
    if (!isDigit(first)) return error.InvalidNumber;

    var sig: u64 = 0;
    var digits: u32 = 0;
    var truncated = false;
    var exp10: i64 = 0;

    if (first == '0') {
        p += 1;
        // TOML 1.0.0 forbids leading zeros like `00`, `01`, `0_0`, `+01`, `-01`.
        if (p < raw.len and (isDigit(raw[p]) or raw[p] == '_')) return error.InvalidNumber;
    } else {
        sig = first - '0';
        digits = 1;
        p += 1;
        var prev_us = false;
        while (p < raw.len) {
            const c = raw[p];
            if (isDigit(c)) {
                prev_us = false;
                const d: u64 = c - '0';
                p += 1;
                if (digits < 19) {
                    sig = sig * 10 + d;
                    digits += 1;
                } else {
                    truncated = true;
                    if (exp10 < 1_000_000_000) exp10 += 1;
                }
            } else if (c == '_') {
                if (prev_us) return error.InvalidNumber;
                prev_us = true;
                p += 1;
            } else {
                break;
            }
        }
        if (prev_us) return error.InvalidNumber;
    }

    // Pure integer (reached end without `.` or `e`/`E`).
    if (p == raw.len) {
        if (truncated) return error.InvalidNumber;
        if (!neg) {
            if (sig > @as(u64, std.math.maxInt(i64))) return error.InvalidNumber;
            return .{ .int = @intCast(sig) };
        }
        const min_i64_mag: u64 = @as(u64, std.math.maxInt(i64)) + 1;
        if (sig > min_i64_mag) return error.InvalidNumber;
        const signed: i64 = @bitCast(@as(u64, 0) -% sig);
        return .{ .int = signed };
    }

    var is_float = false;

    if (raw[p] == '.') {
        is_float = true;
        p += 1;
        if (p >= raw.len or !isDigit(raw[p])) return error.InvalidNumber;
        var prev_us = false;
        while (p < raw.len) {
            const c = raw[p];
            if (isDigit(c)) {
                prev_us = false;
                const d: u64 = c - '0';
                p += 1;
                if (sig == 0 and d == 0) {
                    if (exp10 > -1_000_000_000) exp10 -= 1;
                } else if (digits < 19) {
                    sig = sig * 10 + d;
                    digits += 1;
                    if (exp10 > -1_000_000_000) exp10 -= 1;
                } else {
                    truncated = true;
                }
            } else if (c == '_') {
                if (prev_us) return error.InvalidNumber;
                prev_us = true;
                p += 1;
            } else {
                break;
            }
        }
        if (prev_us) return error.InvalidNumber;
    }

    if (p < raw.len and (raw[p] == 'e' or raw[p] == 'E')) {
        is_float = true;
        p += 1;
        var exp_neg = false;
        if (p < raw.len and raw[p] == '-') {
            exp_neg = true;
            p += 1;
        } else if (p < raw.len and raw[p] == '+') {
            p += 1;
        }
        if (p >= raw.len or !isDigit(raw[p])) return error.InvalidNumber;
        var exp_part: i64 = 0;
        var prev_us = false;
        while (p < raw.len) {
            const c = raw[p];
            if (isDigit(c)) {
                prev_us = false;
                p += 1;
                if (exp_part < 1_000_000_000) exp_part = exp_part * 10 + @as(i64, c - '0');
            } else if (c == '_') {
                if (prev_us) return error.InvalidNumber;
                prev_us = true;
                p += 1;
            } else {
                break;
            }
        }
        if (prev_us) return error.InvalidNumber;
        exp10 = std.math.clamp(
            exp10 + if (exp_neg) -exp_part else exp_part,
            -1_000_000_000,
            1_000_000_000,
        );
    }

    if (!is_float or p != raw.len) return error.InvalidNumber;

    if (sig == 0) {
        return .{ .float = if (neg) -0.0 else 0.0 };
    }

    if (!truncated) {
        if (sig <= (@as(u64, 1) << 53)) {
            if (exp10 == 0) {
                const f: f64 = @floatFromInt(sig);
                return .{ .float = if (neg) -f else f };
            }
            if (exp10 > 0 and exp10 <= 22) {
                const f = @as(f64, @floatFromInt(sig)) * POW10_EXACT[@intCast(exp10)];
                return .{ .float = if (neg) -f else f };
            }
            if (exp10 < 0 and exp10 >= -22) {
                const f = @as(f64, @floatFromInt(sig)) / POW10_EXACT[@intCast(-exp10)];
                return .{ .float = if (neg) -f else f };
            }
        }
        if (eiselLemire(sig, @intCast(exp10))) |f| {
            return .{ .float = if (neg) -f else f };
        }
    }

    return parseFloatFallback(raw);
}

noinline fn parseFloatFallback(raw: []const u8) NumberError!ParsedNumber {
    if (std.mem.indexOfScalar(u8, raw, '_') == null) {
        const f = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber;
        return .{ .float = f };
    }
    // Strip underscores into a stack buffer for typical numbers.
    var clean: [1024]u8 = undefined;
    var n: usize = 0;
    var fits = true;
    for (raw) |c| {
        if (c == '_') continue;
        if (n >= clean.len) {
            fits = false;
            break;
        }
        clean[n] = c;
        n += 1;
    }
    if (fits) {
        const f = std.fmt.parseFloat(f64, clean[0..n]) catch return error.InvalidNumber;
        return .{ .float = f };
    }

    // Compact long float literals with underscores: sign + up to 770 significant
    // digits + optional sticky '1' + adjusted decimal exponent `e<exp>`.
    var i: usize = 0;
    var neg = false;
    var out_len: usize = 0;
    if (i < raw.len and (raw[i] == '-' or raw[i] == '+')) {
        if (raw[i] == '-') {
            neg = true;
            clean[out_len] = '-';
            out_len += 1;
        }
        i += 1;
    }

    const max_sig_digits: usize = 770;
    var sig_digits: usize = 0;
    var seen_dot = false;
    var sticky = false;
    var net_exp: i64 = 0;

    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c == '_') continue;
        if (c == '.') {
            seen_dot = true;
            continue;
        }
        if (c == 'e' or c == 'E') {
            i += 1;
            break;
        }
        if (!isDigit(c)) return error.InvalidNumber;

        if (sig_digits == 0 and c == '0') {
            if (seen_dot and net_exp > -1_000_000_000) net_exp -= 1;
            continue;
        }
        if (sig_digits < max_sig_digits) {
            clean[out_len] = c;
            out_len += 1;
            sig_digits += 1;
            if (seen_dot and net_exp > -1_000_000_000) net_exp -= 1;
        } else {
            if (c != '0') sticky = true;
            if (!seen_dot and net_exp < 1_000_000_000) net_exp += 1;
        }
    }

    if (sig_digits == 0) {
        return .{ .float = if (neg) -0.0 else 0.0 };
    }
    if (sticky) {
        clean[out_len] = '1';
        out_len += 1;
        if (net_exp > -1_000_000_000) net_exp -= 1;
    }

    if (i < raw.len) {
        var exp_neg = false;
        if (raw[i] == '-') {
            exp_neg = true;
            i += 1;
        } else if (raw[i] == '+') {
            i += 1;
        }
        var exp_part: i64 = 0;
        while (i < raw.len) : (i += 1) {
            const c = raw[i];
            if (c == '_') continue;
            if (!isDigit(c)) return error.InvalidNumber;
            if (exp_part < 1_000_000_000) exp_part = exp_part * 10 + @as(i64, c - '0');
        }
        net_exp = std.math.clamp(
            net_exp + if (exp_neg) -exp_part else exp_part,
            -1_000_000_000,
            1_000_000_000,
        );
    }

    const exp_str = std.fmt.bufPrint(clean[out_len..], "e{d}", .{net_exp}) catch return error.InvalidNumber;
    out_len += exp_str.len;
    const f = std.fmt.parseFloat(f64, clean[0..out_len]) catch return error.InvalidNumber;
    return .{ .float = f };
}

inline fn eiselLemire(sig: u64, q: i32) ?f64 {
    if (q < tables.POW5_MIN_EXP or q > tables.POW5_MAX_EXP) return null;
    const lz: u6 = @intCast(@clz(sig));
    const w: u64 = sig << lz;

    const entry = tables.pow5_parse[@intCast(q - tables.POW5_MIN_EXP)];
    const prod1: u128 = @as(u128, w) * @as(u128, entry.hi);
    var upper: u64 = @truncate(prod1 >> 64);
    var lower: u64 = @truncate(prod1);

    if ((upper & 0x1FF) == 0x1FF) {
        const prod2: u128 = @as(u128, w) * @as(u128, entry.lo);
        const mid: u64 = @truncate(prod2 >> 64);
        const add_res = @addWithOverflow(lower, mid);
        lower = add_res[0];
        upper += add_res[1];
        if (lower == std.math.maxInt(u64) and (upper & 0x1FF) == 0x1FF) {
            return null;
        }
    }

    const upperbit: u6 = @intCast(upper >> 63);
    const shift: u6 = upperbit + 9;
    var ret_m54: u64 = upper >> shift;

    const rem_mask: u64 = (@as(u64, 1) << shift) - 1;
    if ((ret_m54 & 1) == 1 and (upper & rem_mask) == 0 and lower <= 1) {
        return null;
    }

    ret_m54 += (ret_m54 & 1);
    var mantissa: u64 = ret_m54 >> 1;

    var exp2: i32 = ((217706 * q) >> 16) + 63 + 1023 - @as(i32, lz) + @as(i32, upperbit);
    if (mantissa >= (@as(u64, 1) << 53)) {
        mantissa >>= 1;
        exp2 += 1;
    }
    if (exp2 <= 0 or exp2 >= 0x7FF) return null;

    const bits: u64 = (@as(u64, @intCast(exp2)) << 52) | (mantissa & ((@as(u64, 1) << 52) - 1));
    return @bitCast(bits);
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "number_parse: TOML 1.0.0 valid integers, floats, and strict rejections" {
    try testing.expectEqual(ParsedNumber{ .int = 0 }, try parseSlice("0"));
    try testing.expectEqual(ParsedNumber{ .int = 0 }, try parseSlice("+0"));
    try testing.expectEqual(ParsedNumber{ .int = 0 }, try parseSlice("-0"));
    try testing.expectEqual(ParsedNumber{ .int = 1_000_000 }, try parseSlice("1_000_000"));
    try testing.expectEqual(ParsedNumber{ .int = std.math.maxInt(i64) }, try parseSlice("9223372036854775807"));
    try testing.expectEqual(ParsedNumber{ .int = std.math.minInt(i64) }, try parseSlice("-9223372036854775808"));
    try testing.expectEqual(ParsedNumber{ .int = 0xDEADBEEF }, try parseSlice("0xDEAD_BEEF"));
    try testing.expectEqual(ParsedNumber{ .int = 0x00987 }, try parseSlice("0x00987"));
    try testing.expectEqual(ParsedNumber{ .int = 0o755 }, try parseSlice("0o7_5_5"));
    try testing.expectEqual(ParsedNumber{ .int = 0b1010 }, try parseSlice("0b10_10"));

    try testing.expectEqual(ParsedNumber{ .float = 3.1415 }, try parseSlice("+3.1415"));
    try testing.expectEqual(ParsedNumber{ .float = 1e6 }, try parseSlice("1e06"));
    try testing.expect(std.math.isPositiveInf((try parseSlice("inf")).float));
    try testing.expect(std.math.isPositiveInf((try parseSlice("+inf")).float));
    try testing.expect(std.math.isNegativeInf((try parseSlice("-inf")).float));
    try testing.expect(std.math.isNan((try parseSlice("nan")).float));

    const bad = [_][]const u8{
        "00",  "01",  "+01",  "-01",                 "0_0",                  "_1",   "1_",   "1__2",
        "1.",  ".5",  "1_.2", "1._2",                "1.e3",                 "1e",   "1e_",  "1e_2",
        "0X1", "0O7", "0B1",  "+0x1",                "-0x1",                 "0x_1", "0x1_", "0x1__2",
        "Inf", "NaN", "NAN",  "9223372036854775808", "-9223372036854775809",
    };
    for (bad) |s| {
        try testing.expectError(error.InvalidNumber, parseSlice(s));
    }
}

test "number_parse: large fractional zero run with compensating exponent and long float without underscores" {
    const alloc = testing.allocator;

    // 0.<10000 zeros>1e10001 == 1.0
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "0.");
    try buf.appendNTimes(alloc, '0', 10_000);
    try buf.appendSlice(alloc, "1e10001");
    try testing.expectEqual(ParsedNumber{ .float = 1.0 }, try parseSlice(buf.items));

    // Valid float >1024 bytes without underscores (forces parseFloatFallback direct slice path)
    buf.clearRetainingCapacity();
    try buf.appendSlice(alloc, "1.");
    try buf.appendNTimes(alloc, '5', 25);
    try buf.appendNTimes(alloc, '0', 1100);
    const parsed_long = try parseSlice(buf.items);
    try testing.expectApproxEqRel(@as(f64, 1.5555555555555556), parsed_long.float, 1e-15);

    // Valid float >1024 bytes WITH underscores (forces compacting fallback path)
    buf.clearRetainingCapacity();
    try buf.appendSlice(alloc, "1_0.");
    for (0..1100) |i| {
        if (i > 0 and i % 4 == 0) try buf.append(alloc, '_');
        try buf.append(alloc, if (i == 0) '5' else '0');
    }
    const parsed_long_us = try parseSlice(buf.items);
    try testing.expectEqual(ParsedNumber{ .float = 10.5 }, parsed_long_us);
}

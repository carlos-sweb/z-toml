//! Portable SIMD primitives and lookup tables for z-toml (TOML 1.0.0).
//!
//! Uses `@Vector(32, u8)` (single AVX2 instructions on x86_64_v3, 2x NEON /
//! SSE2 elsewhere) over 32-byte zero-padded buffers so scanning runs at L1/L2
//! memory bandwidth while enforcing 100% strict TOML 1.0.0 UTF-8 and control
//! character rules.

const std = @import("std");

pub const PAD_BYTES: usize = 32;
pub const Vec32 = @Vector(32, u8);
pub const Vec32i8 = @Vector(32, i8);
pub const Vec16 = @Vector(16, u8);

/// Bare key characters in TOML 1.0.0: `[A-Za-z0-9_-]`.
pub const is_bare_key: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for ('A'..'Z' + 1) |c| t[c] = true;
    for ('a'..'z' + 1) |c| t[c] = true;
    for ('0'..'9' + 1) |c| t[c] = true;
    t['_'] = true;
    t['-'] = true;
    break :blk t;
};

/// Inline whitespace in TOML 1.0.0: space (`0x20`) and horizontal tab (`0x09`).
pub const is_inline_ws: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    t[' '] = true;
    t['\t'] = true;
    break :blk t;
};

/// Value delimiter bytes in TOML 1.0.0.
pub const is_val_delim: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    t[0] = true;
    t[' '] = true;
    t['\t'] = true;
    t['\n'] = true;
    t['\r'] = true;
    t[','] = true;
    t[']'] = true;
    t['}'] = true;
    t['#'] = true;
    break :blk t;
};

/// Hex digit value 0..15, or 0xFF for non-hex bytes.
pub const hex_val: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xFF);
    for ('0'..'9' + 1) |c| t[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| t[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| t[c] = @intCast(c - 'A' + 10);
    break :blk t;
};

/// Lowercase hex digits for `\u00XX` escaping.
pub const hex_lower: [16]u8 = "0123456789abcdef".*;

/// TOML 1.0.0 single-byte escape decode table (`\"`, `\\`, `\b`, `\f`, `\n`,
/// `\r`, `\t`), or `0xFF` for invalid / `\u` / `\U` escapes.
/// Note: `\/` is NOT a valid escape in TOML 1.0.0!
pub const esc_decode: [256]u8 = blk: {
    var t: [256]u8 = @splat(0xFF);
    t['"'] = '"';
    t['\\'] = '\\';
    t['b'] = 0x08;
    t['f'] = 0x0C;
    t['n'] = '\n';
    t['r'] = '\r';
    t['t'] = '\t';
    break :blk t;
};

/// Escape kind for TOML basic string serialization:
/// - 0: emit verbatim
/// - 1: 2-byte escape sequence (`\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`)
/// - 2: 6-byte `\u00XX` escape (control chars `0x00..0x1F` and DEL `0x7F`)
pub const write_esc_kind: [256]u8 = blk: {
    var t: [256]u8 = @splat(0);
    for (0..0x20) |c| t[c] = 2;
    t[0x7F] = 2;
    t['"'] = 1;
    t['\\'] = 1;
    t[0x08] = 1;
    t[0x0C] = 1;
    t['\n'] = 1;
    t['\r'] = 1;
    t['\t'] = 1;
    break :blk t;
};

pub const esc_two: [256][2]u8 = blk: {
    var t: [256][2]u8 = @splat(.{ 0, 0 });
    t['"'] = .{ '\\', '"' };
    t['\\'] = .{ '\\', '\\' };
    t[0x08] = .{ '\\', 'b' };
    t[0x0C] = .{ '\\', 'f' };
    t['\n'] = .{ '\\', 'n' };
    t['\r'] = .{ '\\', 'r' };
    t['\t'] = .{ '\\', 't' };
    break :blk t;
};

/// Forbidden control characters in single-line strings and comments:
/// U+0000..U+0008, U+000A..U+001F, U+007F (TAB 0x09 IS allowed).
pub const is_forbidden_ctrl: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for (0x00..0x09) |c| t[c] = true;
    for (0x0A..0x20) |c| t[c] = true;
    t[0x7F] = true;
    break :blk t;
};

/// Forbidden control characters in multi-line strings (TAB 0x09, LF 0x0A, CR
/// handled specially as CRLF only).
pub const is_forbidden_ml_ctrl: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for (0x00..0x09) |c| t[c] = true;
    for (0x0B..0x20) |c| t[c] = true;
    t[0x7F] = true;
    break :blk t;
};

/// Skip inline whitespace (`' '` and `'\t'`) in a 32-byte padded buffer.
pub inline fn skipInlineWsPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    if (!is_inline_ws[ptr[p]]) return p;
    p += 1;
    if (!is_inline_ws[ptr[p]]) return p;
    p += 1;
    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const ws = (v == @as(Vec32, @splat(' '))) | (v == @as(Vec32, @splat('\t')));
        const non_ws: u32 = ~@as(u32, @bitCast(ws));
        if (non_ws != 0) return p + @ctz(non_ws);
        p += 32;
    }
}

/// Skip `# ...` comment starting right after `#`, validating TOML 1.0.0 comment
/// rules (no control chars `0x00..0x08`, `0x0B..0x1F`, `0x7F`, no bare `\r`,
/// and valid UTF-8). Stops at `\n`, `\r\n`, or `input_len`.
pub fn skipCommentPadded(ptr: [*]const u8, start: usize, input_len: usize) error{ UnexpectedToken, InvalidUtf8 }!usize {
    var p = start;
    const v_ctrl_i8: Vec32i8 = @splat(0x20);
    const v_del: Vec32 = @splat(0x7F);
    var has_non_ascii = false;

    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sv: Vec32i8 = @bitCast(v);
        const special = (sv < v_ctrl_i8) | (v == v_del);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            p += 32;
            continue;
        }
        p += @ctz(mask);
        if (p >= input_len) {
            if (has_non_ascii and !isValidUtf8(ptr[start..input_len])) return error.InvalidUtf8;
            return input_len;
        }
        const c = ptr[p];
        if (c == '\n') {
            if (has_non_ascii and !isValidUtf8(ptr[start..p])) return error.InvalidUtf8;
            return p;
        }
        if (c == '\r') {
            if (p + 1 < input_len and ptr[p + 1] == '\n') {
                if (has_non_ascii and !isValidUtf8(ptr[start..p])) return error.InvalidUtf8;
                return p;
            }
            return error.UnexpectedToken; // bare CR is invalid in TOML 1.0.0
        }
        if (c == '\t') {
            p += 1;
            continue;
        }
        if (c >= 0x80) {
            has_non_ascii = true;
            p += 1;
            const v_ctrl_u8: Vec32 = @splat(0x20);
            while (true) {
                const v2: Vec32 = ptr[p..][0..32].*;
                const sp2 = (v2 < v_ctrl_u8) | (v2 == v_del);
                const m2: u32 = @bitCast(sp2);
                if (m2 == 0) {
                    p += 32;
                    continue;
                }
                p += @ctz(m2);
                if (p >= input_len) {
                    if (!isValidUtf8(ptr[start..input_len])) return error.InvalidUtf8;
                    return input_len;
                }
                const c2 = ptr[p];
                if (c2 == '\n') {
                    if (!isValidUtf8(ptr[start..p])) return error.InvalidUtf8;
                    return p;
                }
                if (c2 == '\r') {
                    if (p + 1 < input_len and ptr[p + 1] == '\n') {
                        if (!isValidUtf8(ptr[start..p])) return error.InvalidUtf8;
                        return p;
                    }
                    return error.UnexpectedToken;
                }
                if (c2 == '\t') {
                    p += 1;
                    continue;
                }
                return error.UnexpectedToken;
            }
        }
        // Forbidden control byte (0x00..0x08, 0x0B..0x1F, 0x7F)
        return error.UnexpectedToken;
    }
}

/// Scan a TOML bare key `[A-Za-z0-9_-]+` starting at `pos` in a padded buffer.
pub inline fn scanBareKeyPadded(ptr: [*]const u8, pos: usize) usize {
    var p = pos;
    while (is_bare_key[ptr[p]]) : (p += 1) {}
    return p;
}

pub const StringScanResult = struct {
    pos: usize,
    has_non_ascii: bool,
};

/// Scan forward inside a single-line basic string (`"..."`) until `"`, `\`,
/// forbidden control byte (`< 0x20` except `\t`, or `0x7F`), or EOF sentinel.
pub inline fn findBasicStringSpecialPadded(ptr: [*]const u8, pos: usize) StringScanResult {
    var p = pos;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl_i8: Vec32i8 = @splat(0x20);
    const v_del: Vec32 = @splat(0x7F);
    var non_ascii = false;

    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sv: Vec32i8 = @bitCast(v);
        const special = (v == v_quote) | (v == v_bs) | (sv < v_ctrl_i8) | (v == v_del);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            p += 32;
            continue;
        }
        const hit = p + @ctz(mask);
        const ch = ptr[hit];
        if (ch == '\t') {
            p = hit + 1;
            continue;
        }
        if (ch >= 0x80) {
            non_ascii = true;
            p = hit + 1;
            // Switch to non-ASCII loop so we don't stop on every UTF-8 byte.
            const v_ctrl_u8: Vec32 = @splat(0x20);
            while (true) {
                const v2: Vec32 = ptr[p..][0..32].*;
                const sp2 = (v2 == v_quote) | (v2 == v_bs) | (v2 < v_ctrl_u8) | (v2 == v_del);
                const m2: u32 = @bitCast(sp2);
                if (m2 == 0) {
                    p += 32;
                    continue;
                }
                const hit2 = p + @ctz(m2);
                if (ptr[hit2] == '\t') {
                    p = hit2 + 1;
                    continue;
                }
                return .{ .pos = hit2, .has_non_ascii = true };
            }
        }
        return .{ .pos = hit, .has_non_ascii = non_ascii };
    }
}

/// Scan forward inside a single-line literal string (`'...'`) until `'`,
/// forbidden control byte (`< 0x20` except `\t`, or `0x7F`), or EOF sentinel.
pub inline fn findLiteralStringSpecialPadded(ptr: [*]const u8, pos: usize) StringScanResult {
    var p = pos;
    const v_sq: Vec32 = @splat('\'');
    const v_ctrl_i8: Vec32i8 = @splat(0x20);
    const v_del: Vec32 = @splat(0x7F);
    var non_ascii = false;

    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const sv: Vec32i8 = @bitCast(v);
        const special = (v == v_sq) | (sv < v_ctrl_i8) | (v == v_del);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            p += 32;
            continue;
        }
        const hit = p + @ctz(mask);
        const ch = ptr[hit];
        if (ch == '\t') {
            p = hit + 1;
            continue;
        }
        if (ch >= 0x80) {
            non_ascii = true;
            p = hit + 1;
            const v_ctrl_u8: Vec32 = @splat(0x20);
            while (true) {
                const v2: Vec32 = ptr[p..][0..32].*;
                const sp2 = (v2 == v_sq) | (v2 < v_ctrl_u8) | (v2 == v_del);
                const m2: u32 = @bitCast(sp2);
                if (m2 == 0) {
                    p += 32;
                    continue;
                }
                const hit2 = p + @ctz(m2);
                if (ptr[hit2] == '\t') {
                    p = hit2 + 1;
                    continue;
                }
                return .{ .pos = hit2, .has_non_ascii = true };
            }
        }
        return .{ .pos = hit, .has_non_ascii = non_ascii };
    }
}

/// Scan forward inside a multi-line basic string (`"""..."""`) until `"`, `\`,
/// `\r`, forbidden control byte (`< 0x20` except `\t` and `\n`, or `0x7F`), or EOF.
pub inline fn findMlBasicSpecialPadded(ptr: [*]const u8, pos: usize) StringScanResult {
    var p = pos;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl_u8: Vec32 = @splat(0x20);
    const v_tab: Vec32 = @splat('\t');
    const v_nl: Vec32 = @splat('\n');
    const v_del: Vec32 = @splat(0x7F);
    var non_ascii: u32 = 0;

    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const bad_ctrl = (v < v_ctrl_u8) & (v != v_tab) & (v != v_nl);
        const sp = (v == v_quote) | (v == v_bs) | bad_ctrl | (v == v_del);
        const m: u32 = @bitCast(sp);
        const hi: u32 = @bitCast(@as(Vec32i8, @bitCast(v)) < @as(Vec32i8, @splat(0)));
        if (m == 0) {
            non_ascii |= hi;
            p += 32;
            continue;
        }
        const off = @ctz(m);
        const prefix_mask: u32 = (@as(u32, 1) << @intCast(off)) -% 1;
        non_ascii |= hi & prefix_mask;
        return .{ .pos = p + off, .has_non_ascii = non_ascii != 0 };
    }
}

/// Scan forward inside a multi-line literal string (`'''...'''`) until `'`, `\r`,
/// forbidden control byte (`< 0x20` except `\t` and `\n`, or `0x7F`), or EOF.
pub inline fn findMlLiteralSpecialPadded(ptr: [*]const u8, pos: usize) StringScanResult {
    var p = pos;
    const v_sq: Vec32 = @splat('\'');
    const v_ctrl_u8: Vec32 = @splat(0x20);
    const v_tab: Vec32 = @splat('\t');
    const v_nl: Vec32 = @splat('\n');
    const v_del: Vec32 = @splat(0x7F);
    var non_ascii: u32 = 0;

    while (true) {
        const v: Vec32 = ptr[p..][0..32].*;
        const bad_ctrl = (v < v_ctrl_u8) & (v != v_tab) & (v != v_nl);
        const sp = (v == v_sq) | bad_ctrl | (v == v_del);
        const m: u32 = @bitCast(sp);
        const hi: u32 = @bitCast(@as(Vec32i8, @bitCast(v)) < @as(Vec32i8, @splat(0)));
        if (m == 0) {
            non_ascii |= hi;
            p += 32;
            continue;
        }
        const off = @ctz(m);
        const prefix_mask: u32 = (@as(u32, 1) << @intCast(off)) -% 1;
        non_ascii |= hi & prefix_mask;
        return .{ .pos = p + off, .has_non_ascii = non_ascii != 0 };
    }
}

/// Parse 4 ASCII hex digits into `u21`, or `null` on invalid hex.
pub inline fn parseHex4(src: *const [4]u8) ?u21 {
    const h0 = hex_val[src[0]];
    const h1 = hex_val[src[1]];
    const h2 = hex_val[src[2]];
    const h3 = hex_val[src[3]];
    if ((h0 | h1 | h2 | h3) == 0xFF) return null;
    return (@as(u21, h0) << 12) | (@as(u21, h1) << 8) | (@as(u21, h2) << 4) | h3;
}

/// Parse 8 ASCII hex digits into a valid Unicode scalar value (`<= 0x10FFFF`,
/// excluding surrogates `0xD800..0xDFFF`), or `null` if invalid.
pub inline fn parseHex8Scalar(src: *const [8]u8) ?u21 {
    var v: u32 = 0;
    inline for (0..8) |i| {
        const h = hex_val[src[i]];
        if (h == 0xFF) return null;
        v = (v << 4) | h;
    }
    if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return null;
    return @intCast(v);
}

/// Validate strict RFC 3629 UTF-8.
pub inline fn isValidUtf8(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes);
}

/// Write a TOML basic-quoted string directly to `dst` using speculative 32-byte
/// SIMD stores. Precondition: `dst` has at least `src.len * 6 + 34` bytes.
pub inline fn writeQuotedStringRaw(dst_in: [*]u8, src: []const u8) [*]u8 {
    var dst = dst_in;
    dst[0] = '"';
    dst += 1;

    var i: usize = 0;
    const v_quote: Vec32 = @splat('"');
    const v_bs: Vec32 = @splat('\\');
    const v_ctrl: Vec32 = @splat(0x20);
    const v_del: Vec32 = @splat(0x7F);

    while (i + 32 <= src.len) {
        const v: Vec32 = src[i..][0..32].*;
        dst[0..32].* = v;
        const special = (v == v_quote) | (v == v_bs) | (v < v_ctrl) | (v == v_del);
        const mask: u32 = @bitCast(special);
        if (mask == 0) {
            i += 32;
            dst += 32;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src[i]);
        i += 1;
        while (i < src.len and write_esc_kind[src[i]] != 0) : (i += 1) {
            dst = writeSpecialByte(dst, src[i]);
        }
    }

    const v16_quote: Vec16 = @splat('"');
    const v16_bs: Vec16 = @splat('\\');
    const v16_ctrl: Vec16 = @splat(0x20);
    const v16_del: Vec16 = @splat(0x7F);

    while (i + 16 <= src.len) {
        const v: Vec16 = src[i..][0..16].*;
        dst[0..16].* = v;
        const special = (v == v16_quote) | (v == v16_bs) | (v < v16_ctrl) | (v == v16_del);
        const mask: u16 = @bitCast(special);
        if (mask == 0) {
            i += 16;
            dst += 16;
            continue;
        }
        const off = @ctz(mask);
        i += off;
        dst += off;
        dst = writeSpecialByte(dst, src[i]);
        i += 1;
        while (i < src.len and write_esc_kind[src[i]] != 0) : (i += 1) {
            dst = writeSpecialByte(dst, src[i]);
        }
    }

    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (write_esc_kind[c] == 0) {
            dst[0] = c;
            dst += 1;
        } else {
            dst = writeSpecialByte(dst, c);
        }
    }

    dst[0] = '"';
    return dst + 1;
}

/// Write a clean TOML basic string (known to contain no `"`, `\`, forbidden
/// control bytes `< 0x20` except `\t`, or `0x7F`) directly via inline vector copies.
pub inline fn writeCleanStringRaw(dst_in: [*]u8, src: []const u8) [*]u8 {
    var dst = dst_in;
    dst[0] = '"';
    dst += 1;
    const len = src.len;
    const s = src.ptr;
    if (len >= 32) {
        if (len <= 256) {
            var i: usize = 0;
            while (i + 32 <= len) : (i += 32) {
                dst[i..][0..32].* = s[i..][0..32].*;
            }
            dst[len - 32 ..][0..32].* = s[len - 32 ..][0..32].*;
        } else {
            @memcpy(dst[0..len], src);
        }
        dst += len;
    } else if (len >= 16) {
        dst[0..16].* = s[0..16].*;
        dst[len - 16 ..][0..16].* = s[len - 16 ..][0..16].*;
        dst += len;
    } else if (len >= 8) {
        dst[0..8].* = s[0..8].*;
        dst[len - 8 ..][0..8].* = s[len - 8 ..][0..8].*;
        dst += len;
    } else if (len >= 4) {
        dst[0..4].* = s[0..4].*;
        dst[len - 4 ..][0..4].* = s[len - 4 ..][0..4].*;
        dst += len;
    } else if (len > 0) {
        dst[0] = s[0];
        if (len >= 2) dst[1] = s[1];
        if (len == 3) dst[2] = s[2];
        dst += len;
    }
    dst[0] = '"';
    return dst + 1;
}

/// Returns `true` if `s` is non-empty and consists solely of TOML bare-key chars.
pub inline fn isBareKeyOnly(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!is_bare_key[c]) return false;
    }
    return true;
}

/// Write a TOML key (bare if valid bare-key, else basic-quoted).
pub inline fn writeKeyRaw(dst: [*]u8, key: []const u8) [*]u8 {
    if (isBareKeyOnly(key)) {
        @memcpy(dst[0..key.len], key);
        return dst + key.len;
    }
    return writeQuotedStringRaw(dst, key);
}

inline fn writeSpecialByte(dst: [*]u8, c: u8) [*]u8 {
    if (write_esc_kind[c] == 1) {
        const pair = esc_two[c];
        dst[0] = pair[0];
        dst[1] = pair[1];
        return dst + 2;
    }
    dst[0] = '\\';
    dst[1] = 'u';
    dst[2] = '0';
    dst[3] = '0';
    dst[4] = hex_lower[c >> 4];
    dst[5] = hex_lower[c & 0xF];
    return dst + 6;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "simd: bare keys, comments, and control char rejection" {
    var buf: [128]u8 = @splat(0);
    const s = "my_key-01 = 42 # comment ok\t!\n";
    @memcpy(buf[0..s.len], s);
    try testing.expectEqual(@as(usize, 9), scanBareKeyPadded(&buf, 0));
    const end_c = try skipCommentPadded(&buf, 16, s.len);
    try testing.expectEqual(@as(usize, s.len - 1), end_c);

    // Control byte 0x07 inside comment is forbidden in TOML 1.0.0.
    buf[20] = 0x07;
    try testing.expectError(error.UnexpectedToken, skipCommentPadded(&buf, 16, s.len));

    // Long valid UTF-8 comment advances through unsigned SIMD path.
    var ubuf: [256]u8 = @splat(0);
    const valid_utf8 = "# café 🌍 áéíóú áéíóú áéíóú áéíóú áéíóú áéíóú áéíóú áéíóú áéíóú áéíóú \n";
    @memcpy(ubuf[0..valid_utf8.len], valid_utf8);
    const u_end = try skipCommentPadded(&ubuf, 1, valid_utf8.len);
    try testing.expectEqual(@as(usize, valid_utf8.len - 1), u_end);

    // Invalid UTF-8 inside comment returns error.InvalidUtf8.
    ubuf[10] = 0xFF;
    try testing.expectError(error.InvalidUtf8, skipCommentPadded(&ubuf, 1, valid_utf8.len));
}

test "simd: writeQuotedStringRaw escapes DEL and controls" {
    var out: [256]u8 = undefined;
    const end = writeQuotedStringRaw(&out, "a\"b\\c\n\t\x01\x7f");
    const len = @intFromPtr(end) - @intFromPtr(&out);
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\t\\u0001\\u007f\"", out[0..len]);
}

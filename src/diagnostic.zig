//! Structured error diagnostics for z-toml (zero hot-path overhead).
//!
//! Line and column numbers are computed lazily on the cold error path only,
//! leaving the SIMD parsing hot path completely untouched.
const std = @import("std");

/// Stable numeric error codes exposed across both Zig and C-ABI v1 (`ZTOML_ERR_*`).
pub const ErrorCode = enum(u32) {
    ok = 0,
    unexpected_token = 1,
    unexpected_end = 2,
    unterminated_string = 3,
    invalid_escape = 4,
    invalid_number = 5,
    invalid_datetime = 6,
    invalid_utf8 = 7,
    duplicate_key = 8,
    depth_exceeded = 9,
    unsupported_feature = 10,
    unserializable = 11,
    circular_structure = 12,
    out_of_memory = 13,
    invalid_argument = 14,

    pub fn fromUint(raw: u32) ?ErrorCode {
        if (raw > @backingInt(ErrorCode.invalid_argument)) return null;
        return @fromBackingInt(@intCast(raw));
    }

    /// Stable `SCREAMING_SNAKE_CASE` error identifier.
    pub fn name(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "OK",
            .unexpected_token => "UNEXPECTED_TOKEN",
            .unexpected_end => "UNEXPECTED_END",
            .unterminated_string => "UNTERMINATED_STRING",
            .invalid_escape => "INVALID_ESCAPE",
            .invalid_number => "INVALID_NUMBER",
            .invalid_datetime => "INVALID_DATETIME",
            .invalid_utf8 => "INVALID_UTF8",
            .duplicate_key => "DUPLICATE_KEY",
            .depth_exceeded => "DEPTH_EXCEEDED",
            .unsupported_feature => "UNSUPPORTED_FEATURE",
            .unserializable => "UNSERIALIZABLE",
            .circular_structure => "CIRCULAR_STRUCTURE",
            .out_of_memory => "OUT_OF_MEMORY",
            .invalid_argument => "INVALID_ARGUMENT",
        };
    }

    /// Concise human-readable reason for the error code.
    pub fn description(self: ErrorCode) [:0]const u8 {
        return switch (self) {
            .ok => "",
            .unexpected_token => "unexpected token in TOML",
            .unexpected_end => "unexpected end of TOML input",
            .unterminated_string => "unterminated TOML string",
            .invalid_escape => "invalid escape sequence in TOML string",
            .invalid_number => "invalid TOML number literal",
            .invalid_datetime => "invalid RFC 3339 / TOML date-time literal",
            .invalid_utf8 => "invalid UTF-8 byte sequence",
            .duplicate_key => "duplicate key or redefined table",
            .depth_exceeded => "maximum TOML nesting depth exceeded",
            .unsupported_feature => "unsupported TOML feature",
            .unserializable => "value cannot be serialized to TOML",
            .circular_structure => "converting circular structure to TOML",
            .out_of_memory => "out of memory",
            .invalid_argument => "invalid null pointer or document argument",
        };
    }
};

/// Detailed diagnostic populated only when parsing or validation fails.
pub const Diagnostic = struct {
    code: ErrorCode = .ok,
    /// 0-based byte offset in the original input buffer (0 if N/A).
    offset: usize = 0,
    /// 1-based line number (0 if N/A).
    line: u32 = 0,
    /// 1-based Unicode codepoint column within `line` (0 if N/A).
    column: u32 = 0,

    pub fn fromErrorCode(code: ErrorCode, input: ?[]const u8, raw_offset: usize) Diagnostic {
        if (input) |src| {
            const loc = computeLineCol(src, raw_offset);
            return .{
                .code = code,
                .offset = loc.offset,
                .line = loc.line,
                .column = loc.column,
            };
        }
        return .{ .code = code };
    }

    pub fn formatMessage(self: Diagnostic, buf: *[256]u8) [:0]const u8 {
        if (self.code == .ok) {
            buf[0] = 0;
            return buf[0..0 :0];
        }
        const s = (if (self.line > 0)
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "TOML [{s}] at {d}:{d}: {s}", .{
                self.code.name(),
                self.line,
                self.column,
                self.code.description(),
            })
        else
            std.fmt.bufPrint(buf[0 .. buf.len - 1], "TOML [{s}]: {s}", .{
                self.code.name(),
                self.code.description(),
            })) catch {
            const desc = self.code.description();
            const n = @min(desc.len, buf.len - 1);
            @memcpy(buf[0..n], desc[0..n]);
            buf[n] = 0;
            return buf[0..n :0];
        };
        buf[s.len] = 0;
        return buf[0..s.len :0];
    }
};

pub fn errorNameFromCode(raw_code: u32) [:0]const u8 {
    if (ErrorCode.fromUint(raw_code)) |c| return c.name();
    return "UNKNOWN";
}

/// Cold-path line/column calculator from a 0-based byte offset.
/// `column` is counted in Unicode codepoints (ignoring UTF-8 continuation bytes).
pub fn computeLineCol(input: []const u8, raw_offset: usize) struct { offset: usize, line: u32, column: u32 } {
    const off = @min(raw_offset, input.len);
    var line: u32 = 1;
    var col: u32 = 1;
    var i: usize = 0;
    while (i < off) {
        const b = input[i];
        if (b == '\r') {
            if (i + 1 < off and input[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            line +|= 1;
            col = 1;
        } else if (b == '\n') {
            i += 1;
            line +|= 1;
            col = 1;
        } else {
            if ((b & 0xC0) != 0x80) {
                col +|= 1;
            }
            i += 1;
        }
    }
    return .{ .offset = off, .line = line, .column = col };
}

test "diagnostic: computeLineCol counts columns in Unicode codepoints" {
    const s = "café = 1\na😀b = 2\n";
    // "café = 1": 'c'(1) 'a'(2) 'f'(3) 'é'(4, 2 bytes) ' '(5) '='(6)
    const l1 = computeLineCol(s, 6);
    try std.testing.expectEqual(@as(u32, 1), l1.line);
    try std.testing.expectEqual(@as(u32, 6), l1.column);

    // Line 2 starts at byte 10 ("a😀b"): 'a'(1) '😀'(2, 4 bytes) 'b'(3)
    const l2_b = computeLineCol(s, 15);
    try std.testing.expectEqual(@as(u32, 2), l2_b.line);
    try std.testing.expectEqual(@as(u32, 3), l2_b.column);
}

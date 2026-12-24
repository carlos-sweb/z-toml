//! TOML 1.0.0 native Date/Time types, strict Gregorian parser/validator,
//! compact 16-byte `Node` bit-packing, and zero-allocation RFC 3339 formatter.
//!
//! Supports all 4 TOML 1.0.0 temporal types:
//! - `offset_datetime` (`1979-05-27T07:32:00Z`, `1979-05-27 00:32:00.999999-07:00`)
//! - `local_datetime`  (`1979-05-27T07:32:00`, `1979-05-27 07:32:00.123`)
//! - `local_date`      (`1979-05-27`)
//! - `local_time`      (`07:32:00`, `00:32:00.999999`)

const std = @import("std");

pub const MAX_DATETIME_BYTES: usize = 40;

pub const DateTimeKind = enum(u2) {
    offset_datetime = 0,
    local_datetime = 1,
    local_date = 2,
    local_time = 3,
};

pub const DateTime = struct {
    kind: DateTimeKind,
    year: u16 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    /// 0 means no fractional seconds; 1..9 stores the number of fractional digits
    /// parsed (preserving precision for clean formatting/round-trip).
    frac_digits: u4 = 0,
    /// Nanoseconds (`0..999_999_999`), left-aligned (e.g. `.5` -> `500_000_000`).
    nanosecond: u32 = 0,
    /// For `.offset_datetime`: `true` if `Z`/`z`, `false` if explicit `±HH:MM`.
    is_utc_z: bool = false,
    /// For `.offset_datetime`: `true` if explicit `-00:00` (RFC 3339 unknown local offset).
    is_neg_zero_offset: bool = false,
    /// For `.offset_datetime` when `!is_utc_z`: offset in minutes (`-1439..+1439`).
    offset_minutes: i16 = 0,

    /// Pack into `(meta_upper_60_bits, payload_u64)` for 16-byte `Document.Node`.
    pub inline fn packMetaUpper(self: DateTime) u64 {
        const tz_enc: u64 = if (self.is_utc_z)
            0
        else if (self.is_neg_zero_offset)
            2880
        else
            @as(u64, @intCast(@as(i32, self.offset_minutes) + 1440));
        return (@as(u64, self.frac_digits) << 4) |
            (@as(u64, self.year) << 8) |
            (@as(u64, self.month) << 22) |
            (@as(u64, self.day) << 26) |
            (@as(u64, self.hour) << 31) |
            (@as(u64, self.minute) << 36) |
            (@as(u64, self.second) << 42) |
            (tz_enc << 48);
    }

    pub inline fn unpack(kind: DateTimeKind, meta: u64, payload_u: u64) DateTime {
        const tz_enc: u32 = @intCast((meta >> 48) & 0x1FFF);
        return .{
            .kind = kind,
            .frac_digits = @intCast((meta >> 4) & 0xF),
            .year = @intCast((meta >> 8) & 0x3FFF),
            .month = @intCast((meta >> 22) & 0xF),
            .day = @intCast((meta >> 26) & 0x1F),
            .hour = @intCast((meta >> 31) & 0x1F),
            .minute = @intCast((meta >> 36) & 0x3F),
            .second = @intCast((meta >> 42) & 0x3F),
            .is_utc_z = tz_enc == 0,
            .is_neg_zero_offset = tz_enc == 2880,
            .offset_minutes = if (tz_enc == 0 or tz_enc == 2880) 0 else @intCast(@as(i32, @intCast(tz_enc)) - 1440),
            .nanosecond = @intCast(payload_u),
        };
    }

    /// Format this `DateTime` in canonical RFC 3339 / TOML 1.0.0 syntax directly
    /// into `dst` (max 40 bytes, zero allocations).
    pub fn writeRaw(self: DateTime, dst_in: [*]u8) [*]u8 {
        var dst = dst_in;
        if (self.kind != .local_time) {
            dst = write4(dst, self.year);
            dst[0] = '-';
            dst = write2(dst + 1, self.month);
            dst[0] = '-';
            dst = write2(dst + 1, self.day);
            if (self.kind == .local_date) return dst;
            dst[0] = 'T';
            dst += 1;
        }
        dst = write2(dst, self.hour);
        dst[0] = ':';
        dst = write2(dst + 1, self.minute);
        dst[0] = ':';
        dst = write2(dst + 1, self.second);

        if (self.frac_digits > 0) {
            dst[0] = '.';
            dst += 1;
            var fbuf: [9]u8 = undefined;
            var ns = self.nanosecond;
            var j: usize = 9;
            while (j > 0) {
                j -= 1;
                const q = ns / 10;
                fbuf[j] = '0' + @as(u8, @intCast(ns - q * 10));
                ns = q;
            }
            const d: usize = self.frac_digits;
            @memcpy(dst[0..d], fbuf[0..d]);
            dst += d;
        }

        if (self.kind == .offset_datetime) {
            if (self.is_utc_z) {
                dst[0] = 'Z';
                dst += 1;
            } else {
                const neg = self.is_neg_zero_offset or self.offset_minutes < 0;
                const abs_m: u16 = @intCast(if (neg) -@as(i32, self.offset_minutes) else @as(i32, self.offset_minutes));
                dst[0] = if (neg) '-' else '+';
                dst = write2(dst + 1, @intCast(abs_m / 60));
                dst[0] = ':';
                dst = write2(dst + 1, @intCast(abs_m % 60));
            }
        }
        return dst;
    }
};

pub const DateTimeError = error{InvalidDateTime};

inline fn isDigit(c: u8) bool {
    return (c -% '0') < 10;
}

inline fn parse2(s: []const u8) ?u8 {
    if (s.len < 2 or !isDigit(s[0]) or !isDigit(s[1])) return null;
    return (s[0] - '0') * 10 + (s[1] - '0');
}

inline fn parse4(s: []const u8) ?u16 {
    if (s.len < 4 or !isDigit(s[0]) or !isDigit(s[1]) or !isDigit(s[2]) or !isDigit(s[3])) return null;
    return @as(u16, s[0] - '0') * 1000 + @as(u16, s[1] - '0') * 100 + @as(u16, s[2] - '0') * 10 + (s[3] - '0');
}

inline fn isLeapYear(y: u16) bool {
    return (y % 4 == 0 and y % 100 != 0) or (y % 400 == 0);
}

fn daysInMonth(y: u16, m: u8) u8 {
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(y)) 29 else 28,
        else => 0,
    };
}

/// Parse any of the 4 TOML 1.0.0 date/time literals from `raw`.
pub fn parseSlice(raw: []const u8) DateTimeError!DateTime {
    // Local time: HH:MM:SS[.frac]
    if (raw.len >= 8 and raw[2] == ':') {
        var dt = DateTime{ .kind = .local_time };
        const end = try parseTimePart(raw, 0, &dt);
        if (end != raw.len) return error.InvalidDateTime;
        return dt;
    }

    // Date prefix: YYYY-MM-DD
    if (raw.len < 10 or raw[4] != '-' or raw[7] != '-') return error.InvalidDateTime;
    const year = parse4(raw[0..4]) orelse return error.InvalidDateTime;
    const month = parse2(raw[5..7]) orelse return error.InvalidDateTime;
    const day = parse2(raw[8..10]) orelse return error.InvalidDateTime;
    if (month < 1 or month > 12) return error.InvalidDateTime;
    if (day < 1 or day > daysInMonth(year, month)) return error.InvalidDateTime;

    if (raw.len == 10) {
        return .{ .kind = .local_date, .year = year, .month = month, .day = day };
    }

    // Separator between date and time: 'T', 't', or single ' '
    const sep = raw[10];
    if (sep != 'T' and sep != 't' and sep != ' ') return error.InvalidDateTime;

    var dt = DateTime{
        .kind = .local_datetime,
        .year = year,
        .month = month,
        .day = day,
    };
    const time_end = try parseTimePart(raw, 11, &dt);
    if (time_end == raw.len) return dt;

    // Offset suffix: 'Z'/'z' or '±HH:MM'
    dt.kind = .offset_datetime;
    const tz = raw[time_end..];
    if (tz.len == 1 and (tz[0] == 'Z' or tz[0] == 'z')) {
        dt.is_utc_z = true;
        dt.offset_minutes = 0;
        return dt;
    }
    if (tz.len == 6 and (tz[0] == '+' or tz[0] == '-') and tz[3] == ':') {
        const oh = parse2(tz[1..3]) orelse return error.InvalidDateTime;
        const om = parse2(tz[4..6]) orelse return error.InvalidDateTime;
        if (oh > 23 or om > 59) return error.InvalidDateTime;
        const total: i16 = @intCast(@as(i32, oh) * 60 + @as(i32, om));
        dt.is_utc_z = false;
        dt.is_neg_zero_offset = tz[0] == '-' and total == 0;
        dt.offset_minutes = if (tz[0] == '-') -total else total;
        return dt;
    }
    return error.InvalidDateTime;
}

fn parseTimePart(raw: []const u8, start: usize, dt: *DateTime) DateTimeError!usize {
    if (start + 8 > raw.len) return error.InvalidDateTime;
    if (raw[start + 2] != ':' or raw[start + 5] != ':') return error.InvalidDateTime;
    const hour = parse2(raw[start .. start + 2]) orelse return error.InvalidDateTime;
    const minute = parse2(raw[start + 3 .. start + 5]) orelse return error.InvalidDateTime;
    const second = parse2(raw[start + 6 .. start + 8]) orelse return error.InvalidDateTime;
    if (hour > 23 or minute > 59 or second > 60) return error.InvalidDateTime;

    dt.hour = hour;
    dt.minute = minute;
    dt.second = second;

    var p = start + 8;
    if (p < raw.len and raw[p] == '.') {
        p += 1;
        const frac_start = p;
        var ns: u32 = 0;
        var mult: u32 = 100_000_000;
        var kept: u4 = 0;
        while (p < raw.len and isDigit(raw[p])) : (p += 1) {
            if (mult > 0) {
                ns += @as(u32, raw[p] - '0') * mult;
                mult /= 10;
                kept += 1;
            }
        }
        if (p == frac_start) return error.InvalidDateTime; // trailing dot with no digits
        dt.nanosecond = ns;
        dt.frac_digits = kept;
    }
    return p;
}

inline fn write2(dst: [*]u8, v: u8) [*]u8 {
    dst[0] = '0' + (v / 10);
    dst[1] = '0' + (v % 10);
    return dst + 2;
}

inline fn write4(dst: [*]u8, v: u16) [*]u8 {
    dst[0] = '0' + @as(u8, @intCast(v / 1000));
    dst[1] = '0' + @as(u8, @intCast((v / 100) % 10));
    dst[2] = '0' + @as(u8, @intCast((v / 10) % 10));
    dst[3] = '0' + @as(u8, @intCast(v % 10));
    return dst + 4;
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

test "datetime: parse, pack/unpack, format, and Gregorian validation" {
    var buf: [MAX_DATETIME_BYTES]u8 = undefined;

    const odt = try parseSlice("2024-02-29 14:30:15.123456-03:00");
    try testing.expectEqual(DateTimeKind.offset_datetime, odt.kind);
    try testing.expectEqual(@as(u16, 2024), odt.year);
    try testing.expectEqual(@as(i16, -180), odt.offset_minutes);
    const meta = odt.packMetaUpper();
    const unpacked = DateTime.unpack(.offset_datetime, meta, odt.nanosecond);
    try testing.expectEqual(odt, unpacked);
    const end = unpacked.writeRaw(&buf);
    try testing.expectEqualStrings("2024-02-29T14:30:15.123456-03:00", buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);

    const ld = try parseSlice("1979-05-27");
    try testing.expectEqual(DateTimeKind.local_date, ld.kind);
    const lt = try parseSlice("07:32:00.5");
    try testing.expectEqual(DateTimeKind.local_time, lt.kind);
    try testing.expectEqual(@as(u32, 500_000_000), lt.nanosecond);

    // Preserve RFC 3339 `-00:00` offset across pack/unpack/writeRaw.
    const neg_zero = try parseSlice("1979-05-27T07:32:00-00:00");
    try testing.expect(neg_zero.is_neg_zero_offset);
    try testing.expectEqual(@as(i16, 0), neg_zero.offset_minutes);
    const nz_unpacked = DateTime.unpack(.offset_datetime, neg_zero.packMetaUpper(), neg_zero.nanosecond);
    try testing.expectEqual(neg_zero, nz_unpacked);
    const nz_end = nz_unpacked.writeRaw(&buf);
    try testing.expectEqualStrings("1979-05-27T07:32:00-00:00", buf[0 .. @intFromPtr(nz_end) - @intFromPtr(&buf)]);

    // Invalid dates & times
    try testing.expectError(error.InvalidDateTime, parseSlice("2023-02-29")); // non-leap
    try testing.expectError(error.InvalidDateTime, parseSlice("1900-02-29")); // century non-leap
    try testing.expectError(error.InvalidDateTime, parseSlice("2024-04-31"));
    try testing.expectError(error.InvalidDateTime, parseSlice("2024-01-01T24:00:00Z"));
    try testing.expectError(error.InvalidDateTime, parseSlice("2024-01-01T00:00:61Z"));
    try testing.expectError(error.InvalidDateTime, parseSlice("2024-01-01T00:00:00.Z"));
    try testing.expectError(error.InvalidDateTime, parseSlice("2024-01-01T00:00:00+24:00"));
}

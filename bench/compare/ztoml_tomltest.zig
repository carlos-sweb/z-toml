//! Official `toml-lang/toml-test` v2.2.0 decoder & encoder adapter for `z-toml`.
//!
//! Usage:
//!   ztoml_tomltest            # decoder mode: TOML on stdin -> tagged JSON on stdout
//!   ztoml_tomltest --encode   # encoder mode: tagged JSON on stdin -> TOML on stdout
//!
//! In encoder mode, the tagged JSON is converted to TOML, round-tripped through
//! `ztoml.Document.parse` and `ztoml.Document.stringify`, and written to stdout so
//! `toml-test -encoder` directly verifies `Document.stringify` against the full
//! TOML 1.0.0 specification.

const std = @import("std");
const ztoml = @import("ztoml");
const Allocator = std.mem.Allocator;

fn readAllStdin(io: std.Io, allocator: Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    const stdin = std.Io.File.stdin();
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = stdin.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try buf.appendSlice(allocator, chunk[0..n]);
    }
    return buf.toOwnedSlice(allocator);
}

// ============================================================================
// Decoder: ztoml.Document -> toml-test tagged JSON
// ============================================================================

fn writeJsonString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    const hex = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                try out.appendSlice(allocator, "\\u00");
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0xF]);
            },
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn writeTaggedScalar(allocator: Allocator, out: *std.ArrayList(u8), type_name: []const u8, value_str: []const u8) !void {
    try out.appendSlice(allocator, "{\"type\":\"");
    try out.appendSlice(allocator, type_name);
    try out.appendSlice(allocator, "\",\"value\":");
    try writeJsonString(allocator, out, value_str);
    try out.append(allocator, '}');
}

fn writeDocValueAsTaggedJson(allocator: Allocator, out: *std.ArrayList(u8), val: ztoml.Value) !void {
    switch (val.tag()) {
        .table => {
            try out.append(allocator, '{');
            var it = val.tableIterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try writeJsonString(allocator, out, entry.key);
                try out.append(allocator, ':');
                try writeDocValueAsTaggedJson(allocator, out, entry.value);
            }
            try out.append(allocator, '}');
        },
        .array => {
            try out.append(allocator, '[');
            var it = val.arrayIterator();
            var first = true;
            while (it.next()) |elem| {
                if (!first) try out.append(allocator, ',');
                first = false;
                try writeDocValueAsTaggedJson(allocator, out, elem);
            }
            try out.append(allocator, ']');
        },
        .string => try writeTaggedScalar(allocator, out, "string", val.asString().?),
        .bool => try writeTaggedScalar(allocator, out, "bool", if (val.asBool().?) "true" else "false"),
        .int => {
            var buf: [40]u8 = undefined;
            const end = ztoml.number_fmt.writeI64(&buf, val.asInt().?);
            const len = @intFromPtr(end) - @intFromPtr(&buf);
            try writeTaggedScalar(allocator, out, "integer", buf[0..len]);
        },
        .float => {
            var buf: [40]u8 = undefined;
            const end = ztoml.number_fmt.writeTomlFloat(&buf, val.asFloat().?);
            const len = @intFromPtr(end) - @intFromPtr(&buf);
            try writeTaggedScalar(allocator, out, "float", buf[0..len]);
        },
        .offset_datetime, .local_datetime, .local_date, .local_time => {
            const dt = val.asDateTime().?;
            var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
            const end = dt.writeRaw(&buf);
            const len = @intFromPtr(end) - @intFromPtr(&buf);
            const tname: []const u8 = switch (dt.kind) {
                .offset_datetime => "datetime",
                .local_datetime => "datetime-local",
                .local_date => "date-local",
                .local_time => "time-local",
            };
            try writeTaggedScalar(allocator, out, tname, buf[0..len]);
        },
    }
}

// ============================================================================
// Encoder: toml-test tagged JSON -> Document.parse -> Document.stringify -> TOML
// ============================================================================

const EncodeError = error{
    InvalidTaggedJson,
    OutOfMemory,
};

fn isTaggedScalar(obj: std.json.ObjectMap) ?struct { t: []const u8, v: []const u8 } {
    if (obj.count() != 2) return null;
    const tv = obj.get("type") orelse return null;
    const vv = obj.get("value") orelse return null;
    if (tv != .string or vv != .string) return null;
    return .{ .t = tv.string, .v = vv.string };
}

fn appendTomlKey(allocator: Allocator, out: *std.ArrayList(u8), key: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, key.len * 6 + 2);
    const dst = out.items.ptr + out.items.len;
    const end = ztoml.simd.writeKeyRaw(dst, key);
    out.items.len = @intFromPtr(end) - @intFromPtr(out.items.ptr);
}

fn appendTomlString(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.ensureUnusedCapacity(allocator, s.len * 6 + 2);
    const dst = out.items.ptr + out.items.len;
    const end = ztoml.simd.writeQuotedStringRaw(dst, s);
    out.items.len = @intFromPtr(end) - @intFromPtr(out.items.ptr);
}

fn appendTaggedValueInline(allocator: Allocator, out: *std.ArrayList(u8), jv: std.json.Value) EncodeError!void {
    switch (jv) {
        .object => |obj| {
            if (isTaggedScalar(obj)) |sc| {
                if (std.mem.eql(u8, sc.t, "string")) {
                    try appendTomlString(allocator, out, sc.v);
                } else if (std.mem.eql(u8, sc.t, "bool")) {
                    if (std.mem.eql(u8, sc.v, "true") or std.mem.eql(u8, sc.v, "false")) {
                        try out.appendSlice(allocator, sc.v);
                    } else {
                        return EncodeError.InvalidTaggedJson;
                    }
                } else if (std.mem.eql(u8, sc.t, "integer")) {
                    const parsed = ztoml.number_parse.parseSlice(sc.v) catch return EncodeError.InvalidTaggedJson;
                    if (parsed != .int) return EncodeError.InvalidTaggedJson;
                    var buf: [40]u8 = undefined;
                    const end = ztoml.number_fmt.writeI64(&buf, parsed.int);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else if (std.mem.eql(u8, sc.t, "float")) {
                    const fval: f64 = blk: {
                        const parsed = ztoml.number_parse.parseSlice(sc.v) catch {
                            // Fallback for Go-formatted floats like "+Inf", "-Inf", "NaN".
                            if (std.ascii.eqlIgnoreCase(sc.v, "inf") or std.ascii.eqlIgnoreCase(sc.v, "+inf")) {
                                break :blk std.math.inf(f64);
                            } else if (std.ascii.eqlIgnoreCase(sc.v, "-inf")) {
                                break :blk -std.math.inf(f64);
                            } else if (std.ascii.eqlIgnoreCase(sc.v, "nan") or std.ascii.eqlIgnoreCase(sc.v, "+nan") or std.ascii.eqlIgnoreCase(sc.v, "-nan")) {
                                break :blk std.math.nan(f64);
                            }
                            return EncodeError.InvalidTaggedJson;
                        };
                        break :blk switch (parsed) {
                            .float => |f| f,
                            .int => |i| @floatFromInt(i),
                        };
                    };
                    var buf: [40]u8 = undefined;
                    const end = ztoml.number_fmt.writeTomlFloat(&buf, fval);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else if (std.mem.eql(u8, sc.t, "datetime")) {
                    const dt = ztoml.datetime.parseSlice(sc.v) catch return EncodeError.InvalidTaggedJson;
                    if (dt.kind != .offset_datetime) return EncodeError.InvalidTaggedJson;
                    var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
                    const end = dt.writeRaw(&buf);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else if (std.mem.eql(u8, sc.t, "datetime-local")) {
                    const dt = ztoml.datetime.parseSlice(sc.v) catch return EncodeError.InvalidTaggedJson;
                    if (dt.kind != .local_datetime) return EncodeError.InvalidTaggedJson;
                    var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
                    const end = dt.writeRaw(&buf);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else if (std.mem.eql(u8, sc.t, "date-local")) {
                    const dt = ztoml.datetime.parseSlice(sc.v) catch return EncodeError.InvalidTaggedJson;
                    if (dt.kind != .local_date) return EncodeError.InvalidTaggedJson;
                    var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
                    const end = dt.writeRaw(&buf);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else if (std.mem.eql(u8, sc.t, "time-local")) {
                    const dt = ztoml.datetime.parseSlice(sc.v) catch return EncodeError.InvalidTaggedJson;
                    if (dt.kind != .local_time) return EncodeError.InvalidTaggedJson;
                    var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
                    const end = dt.writeRaw(&buf);
                    try out.appendSlice(allocator, buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)]);
                } else {
                    return EncodeError.InvalidTaggedJson;
                }
                return;
            }
            // Inline table.
            try out.append(allocator, '{');
            var it = obj.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.appendSlice(allocator, ", ");
                first = false;
                try appendTomlKey(allocator, out, entry.key_ptr.*);
                try out.appendSlice(allocator, " = ");
                try appendTaggedValueInline(allocator, out, entry.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try out.appendSlice(allocator, ", ");
                try appendTaggedValueInline(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        else => return EncodeError.InvalidTaggedJson,
    }
}

fn encodeTaggedRoot(allocator: Allocator, root_val: std.json.Value) ![]u8 {
    if (root_val != .object) return EncodeError.InvalidTaggedJson;
    if (isTaggedScalar(root_val.object) != null) return EncodeError.InvalidTaggedJson;

    var interim: std.ArrayList(u8) = .empty;
    defer interim.deinit(allocator);

    // Emit each root key as `key = inline_value\n`, then round-trip through
    // Document.parse + Document.stringify so the actual Document serializer is tested.
    var it = root_val.object.iterator();
    while (it.next()) |entry| {
        try appendTomlKey(allocator, &interim, entry.key_ptr.*);
        try interim.appendSlice(allocator, " = ");
        try appendTaggedValueInline(allocator, &interim, entry.value_ptr.*);
        try interim.append(allocator, '\n');
    }

    var doc = try ztoml.Document.parse(allocator, interim.items);
    defer doc.deinit();
    return doc.stringify(allocator);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.c_allocator;

    var encode_mode = false;
    var args = init.minimal.args.iterate();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--encode") or std.mem.eql(u8, arg, "-e")) {
            encode_mode = true;
        }
    }

    const input = try readAllStdin(io, allocator);
    defer allocator.free(input);

    if (encode_mode) {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, input, .{}) catch {
            std.process.exit(1);
        };
        defer parsed.deinit();
        const toml_out = encodeTaggedRoot(allocator, parsed.value) catch {
            std.process.exit(1);
        };
        defer allocator.free(toml_out);
        try std.Io.File.stdout().writeStreamingAll(io, toml_out);
        return;
    }

    var doc = ztoml.Document.parse(allocator, input) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "parse error: {s}\n", .{@errorName(err)}) catch "parse error\n";
        std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
        std.process.exit(1);
    };
    defer doc.deinit();

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try writeDocValueAsTaggedJson(allocator, &out, doc.root());
    try out.append(allocator, '\n');
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

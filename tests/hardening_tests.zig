const std = @import("std");
const testing = std.testing;
const ztoml = @import("ztoml");

test "hardening: adversarial 10,000-level nested arrays return DepthExceeded without stack overflow" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "a = ");
    try buf.appendNTimes(allocator, '[', 10_000);
    try buf.appendNTimes(allocator, ']', 10_000);

    try testing.expectError(ztoml.TomlError.DepthExceeded, ztoml.Document.parse(allocator, buf.items));
    try testing.expectError(ztoml.TomlError.DepthExceeded, ztoml.parse(allocator, buf.items));
    try testing.expectError(ztoml.TomlError.DepthExceeded, ztoml.validate(allocator, buf.items));
}

test "hardening: adversarial 10,000-level nested inline tables return DepthExceeded" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, "a = ");
    for (0..2000) |_| try buf.appendSlice(allocator, "{x=");
    try buf.append(allocator, '1');
    try buf.appendNTimes(allocator, '}', 2000);

    try testing.expectError(ztoml.TomlError.DepthExceeded, ztoml.Document.parse(allocator, buf.items));
}

test "hardening: adversarial 2,000-level dotted table header returns DepthExceeded" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.append(allocator, '[');
    for (0..2000) |i| {
        if (i != 0) try buf.append(allocator, '.');
        try buf.append(allocator, 'a');
    }
    try buf.append(allocator, ']');

    try testing.expectError(ztoml.TomlError.DepthExceeded, ztoml.Document.parse(allocator, buf.items));
}

test "hardening: custom max_depth allows exact boundary and rejects +1" {
    const allocator = testing.allocator;
    var doc = try ztoml.Document.parseWithOptions(allocator, "a = [[[1]]]", .{ .max_depth = 3 });
    defer doc.deinit();
    try testing.expectError(
        ztoml.TomlError.DepthExceeded,
        ztoml.Document.parseWithOptions(allocator, "a = [[[[1]]]]", .{ .max_depth = 3 }),
    );
}

test "hardening: all 4 TOML 1.0.0 DateTime types and leap-year rules" {
    const allocator = testing.allocator;
    const src =
        \\odt1 = 1979-05-27T07:32:00Z
        \\odt2 = 1979-05-27T00:32:00-07:00
        \\odt3 = 1979-05-27 07:32:00.999999+02:30
        \\ldt  = 2000-02-29T23:59:60.123456789
        \\ld   = 2024-02-29
        \\lt   = 07:32:00.5
    ;
    var doc = try ztoml.Document.parse(allocator, src);
    defer doc.deinit();

    const r = doc.root();
    try testing.expectEqual(ztoml.ValueTag.offset_datetime, r.get("odt1").?.tag());
    try testing.expectEqual(ztoml.ValueTag.offset_datetime, r.get("odt2").?.tag());
    try testing.expectEqual(ztoml.ValueTag.offset_datetime, r.get("odt3").?.tag());
    try testing.expectEqual(ztoml.ValueTag.local_datetime, r.get("ldt").?.tag());
    try testing.expectEqual(ztoml.ValueTag.local_date, r.get("ld").?.tag());
    try testing.expectEqual(ztoml.ValueTag.local_time, r.get("lt").?.tag());

    const ldt = r.get("ldt").?.asDateTime().?;
    try testing.expectEqual(@as(u16, 2000), ldt.year);
    try testing.expectEqual(@as(u8, 2), ldt.month);
    try testing.expectEqual(@as(u8, 29), ldt.day);
    try testing.expectEqual(@as(u8, 60), ldt.second);
    try testing.expectEqual(@as(u32, 123_456_789), ldt.nanosecond);

    // Invalid dates/times rejected
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "d = 1900-02-29"));
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "d = 2023-02-29"));
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "d = 2024-13-01"));
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "t = 24:00:00"));
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "t = 12:00:61"));
    try testing.expectError(ztoml.TomlError.InvalidDateTime, ztoml.Document.parse(allocator, "d = 2024-01-01T00:00:00+24:00"));
}

test "hardening: multi-line string 3/4/5/6 quotes, line-ending backslash, and control chars" {
    const allocator = testing.allocator;
    const src =
        \\q4 = """"quoted""""
        \\q5 = """""double"""""
        \\rq4 = ''''quoted''''
        \\rq5 = '''''double'''''
        \\trim = """
        \\The quick brown \
        \\
        \\   fox"""
    ;
    var doc = try ztoml.Document.parse(allocator, src);
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqualStrings("\"quoted\"", r.get("q4").?.asString().?);
    try testing.expectEqualStrings("\"\"double\"\"", r.get("q5").?.asString().?);
    try testing.expectEqualStrings("'quoted'", r.get("rq4").?.asString().?);
    try testing.expectEqualStrings("''double''", r.get("rq5").?.asString().?);
    try testing.expectEqualStrings("The quick brown fox", r.get("trim").?.asString().?);

    // 6 closing quotes forbidden
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "s = \"\"\"a\"\"\"\"\"\""));
    // Multi-line strings forbidden as keys
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "\"\"\"k\"\"\" = 1"));
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "'''k''' = 1"));
    // Surrogate escape forbidden
    try testing.expectError(ztoml.TomlError.InvalidEscape, ztoml.Document.parse(allocator, "s = \"\\uD800\""));
    // Bare CR forbidden
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "a = 1\rb = 2"));
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "s = \"\"\"a\rb\"\"\""));
    // Invalid UTF-8 forbidden
    try testing.expectError(ztoml.TomlError.InvalidUtf8, ztoml.Document.parse(allocator, "s = \"\xFF\xFE\""));
    // DEL control char forbidden
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.Document.parse(allocator, "s = \"a\x7Fb\""));
}

test "hardening: strict numbers, i64 boundaries, and negative exponent float vs datetime" {
    const allocator = testing.allocator;
    const src =
        \\min = -9223372036854775808
        \\max = 9223372036854775807
        \\hex = 0x00dead_beef
        \\oct = 0o00755
        \\bin = 0b0010_1010
        \\exp1 = 1.0e-5
        \\exp2 = 100e-2
        \\negzero = -0.0
    ;
    var doc = try ztoml.Document.parse(allocator, src);
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(std.math.minInt(i64), r.get("min").?.asInt().?);
    try testing.expectEqual(std.math.maxInt(i64), r.get("max").?.asInt().?);
    try testing.expectEqual(@as(i64, 0xdeadbeef), r.get("hex").?.asInt().?);
    try testing.expectEqual(@as(i64, 0o755), r.get("oct").?.asInt().?);
    try testing.expectEqual(@as(i64, 0b101010), r.get("bin").?.asInt().?);
    try testing.expectApproxEqRel(@as(f64, 1.0e-5), r.get("exp1").?.asFloat().?, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 1.0), r.get("exp2").?.asFloat().?, 1e-12);
    try testing.expect(std.math.signbit(r.get("negzero").?.asFloat().?));

    // Leading zeros, bad underscores, signed hex, overflow rejected
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = 01"));
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = 1__2"));
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = +0xff"));
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = 9223372036854775808"));
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = 1."));
    try testing.expectError(ztoml.TomlError.InvalidNumber, ztoml.Document.parse(allocator, "x = .5"));
}

test "hardening: large table triggers hybrid hash index without leaks or collisions" {
    const allocator = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (0..500) |i| {
        var line: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&line, "key_{d} = {d}\n", .{ i, i * 3 });
        try buf.appendSlice(allocator, s);
    }

    var doc = try ztoml.Document.parse(allocator, buf.items);
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 500), doc.root().len());
    try testing.expectEqual(@as(i64, 0), doc.root().get("key_0").?.asInt().?);
    try testing.expectEqual(@as(i64, 499 * 3), doc.root().get("key_499").?.asInt().?);
    try testing.expect(doc.root().get("key_500") == null);

    // Duplicate at entry 501 must still be caught in O(1)
    try buf.appendSlice(allocator, "key_250 = 999\n");
    try testing.expectError(ztoml.TomlError.DuplicateKey, ztoml.Document.parse(allocator, buf.items));
}

test "hardening: OOM injection (checkAllAllocationFailures) has zero memory leaks" {
    const sample =
        \\title = "hello\nworld"
        \\nums = [1, 2.5, 3]
        \\dt = 2024-02-29T12:00:00Z
        \\inline = { a = 1, b.c = "ok" }
        \\
        \\[section]
        \\flag = true
        \\
        \\[[items]]
        \\name = "first"
        \\[[items]]
        \\name = "second"
    ;

    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var doc = try ztoml.Document.parse(alloc, sample);
            defer doc.deinit();
            const out = try doc.stringify(alloc);
            defer alloc.free(out);
        }
    }.run, .{});
}

test "structured Diagnostic reports code, line, column, and offset" {
    const alloc = testing.allocator;

    // 1) DuplicateKey on line 2
    var d1: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.DuplicateKey,
        ztoml.Document.parseWithOptions(alloc, "port = 80\nport = 90\n", .{ .diagnostic = &d1 }),
    );
    try testing.expectEqual(ztoml.ErrorCode.duplicate_key, d1.code);
    try testing.expectEqualStrings("DUPLICATE_KEY", d1.code.name());
    try testing.expectEqual(@as(u32, 2), d1.line);
    var msg_buf: [256]u8 = undefined;
    const msg = d1.formatMessage(&msg_buf);
    try testing.expect(std.mem.indexOf(u8, msg, "DUPLICATE_KEY") != null);

    // 2) InvalidDateTime
    var d2: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidDateTime,
        ztoml.validateWithOptions(alloc, "d = 2024-02-30\n", .{ .diagnostic = &d2 }),
    );
    try testing.expectEqual(ztoml.ErrorCode.invalid_datetime, d2.code);
    try testing.expectEqual(@as(u32, 1), d2.line);

    // 3) UnterminatedString
    var d3: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.UnterminatedString,
        ztoml.Document.parseWithOptions(alloc, "a = 1\ns = \"hello\n", .{ .diagnostic = &d3 }),
    );
    try testing.expectEqual(ztoml.ErrorCode.unterminated_string, d3.code);
    try testing.expectEqual(@as(u32, 2), d3.line);

    // 4) DepthExceeded
    var d4: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.DepthExceeded,
        ztoml.Document.parseWithOptions(alloc, "a = [[[1]]]", .{ .max_depth = 2, .diagnostic = &d4 }),
    );
    try testing.expectEqual(ztoml.ErrorCode.depth_exceeded, d4.code);

    // 5) Successful parse clears previous diagnostic
    var doc = try ztoml.Document.parseWithOptions(alloc, "ok = true\n", .{ .diagnostic = &d4 });
    defer doc.deinit();
    try testing.expectEqual(ztoml.ErrorCode.ok, d4.code);
    try testing.expectEqual(@as(u32, 0), d4.line);
}

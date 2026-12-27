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

test "hardening: max_depth = maxInt(u32) does not overflow and dotted inline tables enforce depth" {
    const alloc = testing.allocator;

    var doc = try ztoml.Document.parseWithOptions(
        alloc,
        "[a.b]\nc = { x.y.z = { k = 1 } }\n",
        .{ .max_depth = std.math.maxInt(u32) },
    );
    defer doc.deinit();

    // `a = { x.y.z = { k = 1 } }`:
    //   outer `{}` = depth 1, `x` = 2, `y` = 3, inner `{ k = 1 }` = 4
    try testing.expectError(
        ztoml.TomlError.DepthExceeded,
        ztoml.Document.parseWithOptions(alloc, "a = { x.y.z = { k = 1 } }\n", .{ .max_depth = 3 }),
    );
    var ok_doc = try ztoml.Document.parseWithOptions(
        alloc,
        "a = { x.y.z = { k = 1 } }\n",
        .{ .max_depth = 4 },
    );
    defer ok_doc.deinit();
}

test "hardening: string diagnostics point at offending byte and comments return InvalidUtf8" {
    const alloc = testing.allocator;

    // Invalid escape inside single-line basic string: s = "abc\q"
    // '\' is at byte offset 8, line 1, col 9 (NOT opening '"' at offset 4)
    var d_esc: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidEscape,
        ztoml.Document.parseWithOptions(alloc, "s = \"abc\\q\"\n", .{ .diagnostic = &d_esc }),
    );
    try testing.expectEqual(ztoml.ErrorCode.invalid_escape, d_esc.code);
    try testing.expectEqual(@as(u32, 1), d_esc.line);
    try testing.expectEqual(@as(u32, 9), d_esc.column);
    try testing.expectEqual(@as(usize, 8), d_esc.offset);

    // Invalid UTF-8 inside single-line basic string: s = "ab\xFF"
    var d_utf8: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidUtf8,
        ztoml.Document.parseWithOptions(alloc, "s = \"ab\xFF\"\n", .{ .diagnostic = &d_utf8 }),
    );
    try testing.expectEqual(ztoml.ErrorCode.invalid_utf8, d_utf8.code);
    try testing.expectEqual(@as(u32, 1), d_utf8.line);
    try testing.expect(d_utf8.offset >= 5);

    // Invalid UTF-8 inside comment returns TomlError.InvalidUtf8
    var d_cmt: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidUtf8,
        ztoml.Document.parseWithOptions(alloc, "a = 1 # bad \xFF comment\n", .{ .diagnostic = &d_cmt }),
    );
    try testing.expectEqual(ztoml.ErrorCode.invalid_utf8, d_cmt.code);
}

test "hardening: header and scalar diagnostics point accurately, countNodes handles wide trees, and -00:00 round-trips" {
    const alloc = testing.allocator;

    // 1) Duplicate standard table header points to line 2, col 1 (NOT line 3)
    var d_hdr: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.DuplicateKey,
        ztoml.Document.parseWithOptions(alloc, "[a]\n[a]\n", .{ .diagnostic = &d_hdr }),
    );
    try testing.expectEqual(@as(u32, 2), d_hdr.line);
    try testing.expectEqual(@as(u32, 1), d_hdr.column);

    // 2) Duplicate array-of-tables header points to line 2, col 1
    var d_aot: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.DuplicateKey,
        ztoml.Document.parseWithOptions(alloc, "[a]\n[[a]]\n", .{ .diagnostic = &d_aot }),
    );
    try testing.expectEqual(@as(u32, 2), d_aot.line);
    try testing.expectEqual(@as(u32, 1), d_aot.column);

    // 3) InvalidNumber points to start of literal (`01` at col 5)
    var d_num: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidNumber,
        ztoml.Document.parseWithOptions(alloc, "x = 01\n", .{ .diagnostic = &d_num }),
    );
    try testing.expectEqual(@as(u32, 1), d_num.line);
    try testing.expectEqual(@as(u32, 5), d_num.column);

    // 4) InvalidDateTime points to start of literal (`2024-02-30` at col 5)
    var d_dt: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.InvalidDateTime,
        ztoml.Document.parseWithOptions(alloc, "d = 2024-02-30\n", .{ .diagnostic = &d_dt }),
    );
    try testing.expectEqual(@as(u32, 1), d_dt.line);
    try testing.expectEqual(@as(u32, 5), d_dt.column);

    // 5) Value.countNodes() on non-root wide (>300 elements) nested structure
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "top = 1\n[sub]\nwide = [");
    for (0..320) |i| {
        if (i > 0) try buf.appendSlice(alloc, ", ");
        try buf.appendSlice(alloc, "1");
    }
    try buf.appendSlice(alloc, "]\ndeep = [[[[42]]]]\n");
    var wide_doc = try ztoml.Document.parse(alloc, buf.items);
    defer wide_doc.deinit();
    // root (1) + top (1) + sub (1 + wide(1+320) + deep(5)) = 329 total; sub = 327
    try testing.expectEqual(@as(usize, 327), wide_doc.root().get("sub").?.countNodes());
    try testing.expectEqual(@as(usize, 329), wide_doc.countNodes());

    // 6) RFC 3339 `-00:00` offset round-trips through parse + stringify
    const dt_src = "ts = 1979-05-27T07:32:00-00:00\n";
    var dt_doc = try ztoml.Document.parse(alloc, dt_src);
    defer dt_doc.deinit();
    const dt_out = try dt_doc.stringify(alloc);
    defer alloc.free(dt_out);
    try testing.expectEqualStrings(dt_src, dt_out);
}

test "hardening: missing '=' checked before duplicate key, dotted DuplicateKey diag, and literal TAB escaping" {
    const alloc = testing.allocator;

    // 1) Truncated duplicate quoted key without '=' returns UnexpectedEnd, not DuplicateKey
    try testing.expectError(
        ztoml.TomlError.UnexpectedEnd,
        ztoml.Document.parse(alloc, "a = 1\n\"a\""),
    );
    // 2) Missing '=' with trailing token returns UnexpectedToken, not DuplicateKey
    try testing.expectError(
        ztoml.TomlError.UnexpectedToken,
        ztoml.Document.parse(alloc, "a = 1\n\"a\" 2"),
    );

    // 3) Dotted duplicate key diagnostic points to line 2, col 1
    var d_dup: ztoml.Diagnostic = .{};
    try testing.expectError(
        ztoml.TomlError.DuplicateKey,
        ztoml.Document.parseWithOptions(alloc, "a.b = 1\na.b = 2\n", .{ .diagnostic = &d_dup }),
    );
    try testing.expectEqual(ztoml.ErrorCode.duplicate_key, d_dup.code);
    try testing.expectEqual(@as(u32, 2), d_dup.line);
    try testing.expectEqual(@as(u32, 1), d_dup.column);

    // 4) Basic string containing literal TAB escapes as \t on stringify and round-trips
    var tab_doc = try ztoml.Document.parse(alloc, "k = \"a\tb\"\n");
    defer tab_doc.deinit();
    try testing.expectEqualStrings("a\tb", tab_doc.root().get("k").?.asString().?);
    const tab_out = try tab_doc.stringify(alloc);
    defer alloc.free(tab_out);
    try testing.expectEqualStrings("k = \"a\\tb\"\n", tab_out);
    var tab_rt = try ztoml.Document.parse(alloc, tab_out);
    defer tab_rt.deinit();
    try testing.expectEqualStrings("a\tb", tab_rt.root().get("k").?.asString().?);
}

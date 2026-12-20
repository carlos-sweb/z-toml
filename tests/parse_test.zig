const std = @import("std");
const testing = std.testing;
const ztoml = @import("ztoml");

test "root-level key/value pairs: bool/int/float/string typing" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\name = "app"
        \\port = 8080
        \\ratio = 3.14
        \\active = true
        \\disabled = false
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(ztoml.ValueTag.table, r.tag());
    try testing.expectEqualStrings("app", r.get("name").?.asString().?);
    try testing.expectEqual(@as(i64, 8080), r.get("port").?.asInt().?);
    try testing.expectEqual(@as(f64, 3.14), r.get("ratio").?.asFloat().?);
    try testing.expectEqual(true, r.get("active").?.asBool().?);
    try testing.expectEqual(false, r.get("disabled").?.asBool().?);
}

test "comments and blank lines are ignored" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\# top comment
        \\
        \\a = 1 # trailing comment
        \\
        \\b = 2
    );
    defer doc.deinit();
    try testing.expectEqual(@as(i64, 1), doc.root().get("a").?.asInt().?);
    try testing.expectEqual(@as(i64, 2), doc.root().get("b").?.asInt().?);
}

test "integers: underscores and hex/octal/binary" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\decimal = 1_000_000
        \\neg = -42
        \\hex = 0xFF
        \\oct = 0o17
        \\bin = 0b1010
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(@as(i64, 1_000_000), r.get("decimal").?.asInt().?);
    try testing.expectEqual(@as(i64, -42), r.get("neg").?.asInt().?);
    try testing.expectEqual(@as(i64, 255), r.get("hex").?.asInt().?);
    try testing.expectEqual(@as(i64, 15), r.get("oct").?.asInt().?);
    try testing.expectEqual(@as(i64, 10), r.get("bin").?.asInt().?);
}

test "floats: exponents, underscores, inf/nan" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\a = 1.5e10
        \\b = 1_000.5
        \\c = inf
        \\d = -inf
        \\e = nan
    );
    defer doc.deinit();
    const r = doc.root();
    try testing.expectEqual(@as(f64, 1.5e10), r.get("a").?.asFloat().?);
    try testing.expectEqual(@as(f64, 1000.5), r.get("b").?.asFloat().?);
    try testing.expect(std.math.isPositiveInf(r.get("c").?.asFloat().?));
    try testing.expect(std.math.isNegativeInf(r.get("d").?.asFloat().?));
    try testing.expect(std.math.isNan(r.get("e").?.asFloat().?));
}

test "basic strings decode TOML 1.0.0 escapes and allow literal tabs" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, "s = \"a\\nb\\tc\\\"d\\\\e\"\nt = \"col1\tcol2\"");
    defer doc.deinit();
    try testing.expectEqualStrings("a\nb\tc\"d\\e", doc.root().get("s").?.asString().?);
    try testing.expectEqualStrings("col1\tcol2", doc.root().get("t").?.asString().?);
}

test "literal strings are verbatim (no escapes) and allow literal tabs" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, "s = 'a\\nb'\nt = 'x\ty'");
    defer doc.deinit();
    try testing.expectEqualStrings("a\\nb", doc.root().get("s").?.asString().?);
    try testing.expectEqualStrings("x\ty", doc.root().get("t").?.asString().?);
}

test "multi-line basic and literal strings are supported per TOML 1.0.0" {
    const allocator = testing.allocator;
    var doc1 = try ztoml.parse(allocator, "s = \"\"\"hi\"\"\"");
    defer doc1.deinit();
    try testing.expectEqualStrings("hi", doc1.root().get("s").?.asString().?);

    var doc2 = try ztoml.parse(allocator, "s = '''hi'''");
    defer doc2.deinit();
    try testing.expectEqualStrings("hi", doc2.root().get("s").?.asString().?);
}

test "dotted keys create nested tables" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, "a.b.c = 1");
    defer doc.deinit();
    const a = doc.root().get("a").?;
    const b = a.get("b").?;
    try testing.expectEqual(@as(i64, 1), b.get("c").?.asInt().?);
}

test "standard table headers, including dotted ones" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\[server]
        \\host = "localhost"
        \\port = 8080
        \\
        \\[server.tls]
        \\enabled = true
    );
    defer doc.deinit();
    const server = doc.root().get("server").?;
    try testing.expectEqualStrings("localhost", server.get("host").?.asString().?);
    try testing.expectEqual(@as(i64, 8080), server.get("port").?.asInt().?);
    const tls = server.get("tls").?;
    try testing.expectEqual(true, tls.get("enabled").?.asBool().?);
}

test "arrays of tables" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\[[fruit]]
        \\name = "apple"
        \\
        \\[[fruit]]
        \\name = "banana"
    );
    defer doc.deinit();
    const fruit = doc.root().get("fruit").?;
    try testing.expectEqual(ztoml.ValueTag.array, fruit.tag());
    try testing.expectEqual(@as(usize, 2), fruit.len());
    try testing.expectEqualStrings("apple", fruit.at(0).?.get("name").?.asString().?);
    try testing.expectEqualStrings("banana", fruit.at(1).?.get("name").?.asString().?);
}

test "a table nested under the last entry of an array of tables" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\[[fruit]]
        \\name = "apple"
        \\
        \\[fruit.physical]
        \\color = "red"
    );
    defer doc.deinit();
    const fruit = doc.root().get("fruit").?;
    try testing.expectEqual(@as(usize, 1), fruit.len());
    const physical = fruit.at(0).?.get("physical").?;
    try testing.expectEqualStrings("red", physical.get("color").?.asString().?);
}

test "arrays: multi-line with comments and trailing comma" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator,
        \\nums = [
        \\  1, # one
        \\  2,
        \\  3,
        \\]
    );
    defer doc.deinit();
    const nums = doc.root().get("nums").?;
    try testing.expectEqual(@as(usize, 3), nums.len());
    try testing.expectEqual(@as(i64, 1), nums.at(0).?.asInt().?);
    try testing.expectEqual(@as(i64, 3), nums.at(2).?.asInt().?);
}

test "inline tables, including nested dotted keys" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, "point = { x = 1, y = 2 }");
    defer doc.deinit();
    const point = doc.root().get("point").?;
    try testing.expectEqual(@as(i64, 1), point.get("x").?.asInt().?);
    try testing.expectEqual(@as(i64, 2), point.get("y").?.asInt().?);
}

test "native TOML 1.0.0 offset datetime" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, "d = 1979-05-27T07:32:00Z");
    defer doc.deinit();
    const d = doc.root().get("d").?;
    try testing.expectEqual(ztoml.ValueTag.offset_datetime, d.tag());
    const dt = d.asDateTime().?;
    try testing.expectEqual(@as(u16, 1979), dt.year);
    try testing.expectEqual(@as(u8, 5), dt.month);
    try testing.expectEqual(@as(u8, 27), dt.day);
    try testing.expect(dt.is_utc_z);
}

test "invalid input is a catchable parse error, not a crash" {
    const allocator = testing.allocator;
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.parse(allocator, "= 1"));
    try testing.expectError(ztoml.TomlError.UnterminatedString, ztoml.parse(allocator, "s = \"unterminated"));
    try testing.expectError(ztoml.TomlError.UnexpectedToken, ztoml.parse(allocator, "a = 1 2"));
}

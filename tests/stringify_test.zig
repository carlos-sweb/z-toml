const std = @import("std");
const testing = std.testing;
const ztoml = @import("ztoml");

fn parseAndStringify(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var doc = try ztoml.parse(allocator, src);
    defer doc.deinit();
    return try doc.stringify(allocator);
}

test "stringify scalars at the root" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator,
        \\name = "app"
        \\port = 8080
        \\active = true
    );
    defer allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "name = \"app\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "port = 8080\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "active = true\n") != null);
}

test "stringify a nested table as a [table] section, after root scalars" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator,
        \\[server]
        \\host = "localhost"
        \\
        \\# Root scalar parsed via dotted or before header:
    );
    defer allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "[server]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "host = \"localhost\"") != null);

    const out2 = try parseAndStringify(allocator,
        \\name = "app"
        \\server.host = "localhost"
    );
    defer allocator.free(out2);
    const name_at = std.mem.indexOf(u8, out2, "name = \"app\"").?;
    const table_at = std.mem.indexOf(u8, out2, "[server]").?;
    try testing.expect(name_at < table_at);
    try testing.expect(std.mem.indexOf(u8, out2, "host = \"localhost\"") != null);
}

test "stringify an array of tables as [[table]] sections" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator,
        \\[[fruit]]
        \\name = "apple"
        \\
        \\[[fruit]]
        \\name = "banana"
    );
    defer allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "[[fruit]]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "name = \"apple\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "name = \"banana\"") != null);
}

test "stringify an array of scalars inline" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "nums = [1, 2]");
    defer allocator.free(out);
    try testing.expectEqualStrings("nums = [1, 2]\n", out);
}

test "stringify preserves literal tabs in clean basic strings and escapes control chars" {
    const allocator = testing.allocator;
    const out = try parseAndStringify(allocator, "a = \"x\ty\"\nb = \"x\\ny\"\n");
    defer allocator.free(out);
    var doc2 = try ztoml.parse(allocator, out);
    defer doc2.deinit();
    try testing.expectEqualStrings("x\ty", doc2.root().get("a").?.asString().?);
    try testing.expectEqualStrings("x\ny", doc2.root().get("b").?.asString().?);
}

const std = @import("std");
const testing = std.testing;
const ztoml = @import("ztoml");

test "parse -> stringify -> parse is stable (Cargo.toml-shaped document)" {
    const allocator = testing.allocator;
    const src =
        \\name = "app"
        \\version = "1.0.0"
        \\
        \\[server]
        \\host = "localhost"
        \\port = 8080
        \\
        \\[[fruit]]
        \\name = "apple"
        \\
        \\[[fruit]]
        \\name = "banana"
    ;
    var doc1 = try ztoml.parse(allocator, src);
    defer doc1.deinit();

    const out = try doc1.stringify(allocator);
    defer allocator.free(out);

    var doc2 = try ztoml.parse(allocator, out);
    defer doc2.deinit();

    const r = doc2.root();
    try testing.expectEqualStrings("app", r.get("name").?.asString().?);
    try testing.expectEqualStrings("1.0.0", r.get("version").?.asString().?);
    const server = r.get("server").?;
    try testing.expectEqualStrings("localhost", server.get("host").?.asString().?);
    try testing.expectEqual(@as(i64, 8080), server.get("port").?.asInt().?);
    const fruit = r.get("fruit").?;
    try testing.expectEqual(@as(usize, 2), fruit.len());
    try testing.expectEqualStrings("apple", fruit.at(0).?.get("name").?.asString().?);
    try testing.expectEqualStrings("banana", fruit.at(1).?.get("name").?.asString().?);
}

const std = @import("std");
const testing = std.testing;
const ztoml = @import("ztoml");

// Cross-checked against Python's `tomllib.load()` on the same document.
const sample =
    \\name = "z-toml"
    \\version = "0.1.0"
    \\description = "A pure-Zig TOML 1.0.0 parser"
    \\keywords = ["toml", "config", "zig"]
    \\edition = 2021
    \\rating = 4.5
    \\
    \\[package.metadata]
    \\authors = ["carlos"]
    \\license = "MIT"
    \\
    \\[dependencies]
    \\alpha = { path = "../alpha", version = "0.1.0" }
    \\beta = { path = "../beta" }
    \\
    \\[[bin]]
    \\name = "cli"
    \\path = "src/main.zig"
    \\
    \\[[bin]]
    \\name = "worker"
    \\path = "src/worker.zig"
;

test "cross-check: sample document matches Python tomllib's structure" {
    const allocator = testing.allocator;
    var doc = try ztoml.parse(allocator, sample);
    defer doc.deinit();

    const r = doc.root();
    try testing.expectEqualStrings("z-toml", r.get("name").?.asString().?);
    try testing.expectEqualStrings("0.1.0", r.get("version").?.asString().?);
    try testing.expectEqual(@as(i64, 2021), r.get("edition").?.asInt().?);
    try testing.expectEqual(@as(f64, 4.5), r.get("rating").?.asFloat().?);

    const keywords = r.get("keywords").?;
    try testing.expectEqual(@as(usize, 3), keywords.len());
    try testing.expectEqualStrings("toml", keywords.at(0).?.asString().?);
    try testing.expectEqualStrings("zig", keywords.at(2).?.asString().?);

    const authors = r.get("package").?.get("metadata").?.get("authors").?;
    try testing.expectEqualStrings("carlos", authors.at(0).?.asString().?);

    const alpha_dep = r.get("dependencies").?.get("alpha").?;
    try testing.expectEqualStrings("../alpha", alpha_dep.get("path").?.asString().?);
    try testing.expectEqualStrings("0.1.0", alpha_dep.get("version").?.asString().?);

    const bins = r.get("bin").?;
    try testing.expectEqual(@as(usize, 2), bins.len());
    try testing.expectEqualStrings("cli", bins.at(0).?.get("name").?.asString().?);
    try testing.expectEqualStrings("worker", bins.at(1).?.get("name").?.asString().?);
}

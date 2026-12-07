//! z-toml benchmark harness for cross-engine comparison.
//!
//! Usage:
//!   ztoml_xbench <corpus_dir> [--mode doc|gpa|arena]
//!
//! Outputs a single JSON object on stdout following the common benchmark protocol.

const std = @import("std");
const ztoml = @import("ztoml");
const zvalue = @import("zvalue");
const Allocator = std.mem.Allocator;
const JSValue = zvalue.JSValue;

const CASE_IDS = [_][]const u8{
    "cargo_workspace",
    "pyproject_large",
    "numbers_heavy",
    "strings_multiline",
    "datetimes_heavy",
    "small_config",
};

const Mode = enum { doc, gpa, arena };

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn countNodesJS(v: JSValue, gpa: Allocator) !u64 {
    return switch (v.unpack()) {
        .array => |box| blk: {
            var n: u64 = 1;
            for (box.value.toSlice()) |item| {
                n += try countNodesJS(item, gpa);
            }
            break :blk n;
        },
        .object => |box| blk: {
            var n: u64 = 1;
            const keys = try box.value.keys(gpa);
            defer gpa.free(keys);
            for (keys) |k| {
                n += try countNodesJS(box.value.get(k).?, gpa);
            }
            break :blk n;
        },
        else => 1,
    };
}

fn medianF64(samples: []f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return samples[samples.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.c_allocator;

    var args = init.minimal.args.iterate();
    _ = args.next();
    const corpus_dir = args.next() orelse "bench/compare/corpus";
    var mode: Mode = .doc;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode")) {
            const m = args.next() orelse "doc";
            if (std.mem.eql(u8, m, "arena")) {
                mode = .arena;
            } else if (std.mem.eql(u8, m, "gpa")) {
                mode = .gpa;
            } else {
                mode = .doc;
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    const eng_name: []const u8 = switch (mode) {
        .doc => "ztoml_doc",
        .arena => "ztoml_arena",
        .gpa => "ztoml_gpa",
    };
    try w.print("{{\"engine\":\"{s}\",\"version\":\"0.3.0\",\"cases\":{{", .{eng_name});

    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();

    for (CASE_IDS, 0..) |cid, idx| {
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.toml", .{ corpus_dir, cid });
        defer gpa.free(path);
        const input = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
        defer gpa.free(input);

        if (idx != 0) try w.writeAll(",");

        const is_small = input.len < 4096;
        const parse_iters: usize = if (is_small) 2_000 else if (input.len < 500_000) 8 else 4;
        const str_iters: usize = if (is_small) 2_000 else if (input.len < 500_000) 8 else 4;

        if (mode == .doc) {
            var warm_doc = try ztoml.Document.parse(gpa, input);
            defer warm_doc.deinit();
            const checksum: u64 = warm_doc.countNodes();

            const warm_out = try warm_doc.stringify(gpa);
            const stringify_bytes = warm_out.len;
            gpa.free(warm_out);

            var parse_samples: [5]f64 = undefined;
            for (&parse_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..parse_iters) |_| {
                    var d = try ztoml.Document.parse(gpa, input);
                    std.mem.doNotOptimizeAway(d.nodes.ptr);
                    d.deinit();
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(parse_iters));
            }

            var str_samples: [5]f64 = undefined;
            for (&str_samples) |*slot| {
                const t0 = nowNs(io);
                for (0..str_iters) |_| {
                    const s = try warm_doc.stringify(gpa);
                    std.mem.doNotOptimizeAway(s.ptr);
                    gpa.free(s);
                }
                const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
                slot.* = elapsed / @as(f64, @floatFromInt(str_iters));
            }

            const parse_ns = medianF64(&parse_samples);
            const parse_mbps = (@as(f64, @floatFromInt(input.len)) / (1024.0 * 1024.0)) / (parse_ns / 1e9);
            const str_ns = medianF64(&str_samples);
            const str_mbps = (@as(f64, @floatFromInt(stringify_bytes)) / (1024.0 * 1024.0)) / (str_ns / 1e9);

            try w.print(
                "\"{s}\":{{\"bytes\":{d},\"parse_mbps\":{d:.2},\"parse_ns\":{d:.1},\"stringify_mbps\":{d:.2},\"stringify_ns\":{d:.1},\"stringify_bytes\":{d},\"checksum\":{d}}}",
                .{ cid, input.len, parse_mbps, parse_ns, str_mbps, str_ns, stringify_bytes, checksum },
            );
            continue;
        }

        var warmup_val = try ztoml.parse(gpa, input);
        defer warmup_val.deinit();

        const checksum = try countNodesJS(warmup_val, gpa);
        const warm_out = try ztoml.stringify(gpa, warmup_val);
        const stringify_bytes = warm_out.len;
        gpa.free(warm_out);

        var parse_samples: [5]f64 = undefined;
        for (&parse_samples) |*slot| {
            const t0 = nowNs(io);
            for (0..parse_iters) |_| {
                if (mode == .arena) {
                    const v = try ztoml.parse(arena_inst.allocator(), input);
                    std.mem.doNotOptimizeAway(v);
                    _ = arena_inst.reset(.retain_capacity);
                } else {
                    var v = try ztoml.parse(gpa, input);
                    std.mem.doNotOptimizeAway(v);
                    v.deinit();
                }
            }
            const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
            slot.* = elapsed / @as(f64, @floatFromInt(parse_iters));
        }

        var str_samples: [5]f64 = undefined;
        for (&str_samples) |*slot| {
            const t0 = nowNs(io);
            for (0..str_iters) |_| {
                if (mode == .arena) {
                    const s = try ztoml.stringify(arena_inst.allocator(), warmup_val);
                    std.mem.doNotOptimizeAway(s.ptr);
                    _ = arena_inst.reset(.retain_capacity);
                } else {
                    const s = try ztoml.stringify(gpa, warmup_val);
                    std.mem.doNotOptimizeAway(s.ptr);
                    gpa.free(s);
                }
            }
            const elapsed = @as(f64, @floatFromInt(nowNs(io) - t0));
            slot.* = elapsed / @as(f64, @floatFromInt(str_iters));
        }

        const parse_ns = medianF64(&parse_samples);
        const parse_mbps = (@as(f64, @floatFromInt(input.len)) / (1024.0 * 1024.0)) / (parse_ns / 1e9);
        const str_ns = medianF64(&str_samples);
        const str_mbps = (@as(f64, @floatFromInt(stringify_bytes)) / (1024.0 * 1024.0)) / (str_ns / 1e9);

        try w.print(
            "\"{s}\":{{\"bytes\":{d},\"parse_mbps\":{d:.2},\"parse_ns\":{d:.1},\"stringify_mbps\":{d:.2},\"stringify_ns\":{d:.1},\"stringify_bytes\":{d},\"checksum\":{d}}}",
            .{ cid, input.len, parse_mbps, parse_ns, str_mbps, str_ns, stringify_bytes, checksum },
        );
    }

    try w.writeAll("}}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}

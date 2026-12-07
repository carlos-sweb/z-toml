//! Iterative, high-performance `z-value` `JSValue` bridge for `z-toml`.
//!
//! - `parse` / `parseWithOptions`: parses TOML 1.0.0 via `Document.parseWithOptions`
//!   (inheriting 100% TOML 1.0.0 compliance, SIMD speed, and `DepthExceeded`) and
//!   materializes an owned `JSValue` tree iteratively with pre-sized containers.
//!   TOML datetimes/dates/times map to RFC 3339 `JSValue` strings (preserving full
//!   compatibility with `z-run` and existing `z-toml` callers).
//! - `stringify` / `stringifyWithOptions`: iterative, direct-buffer serializer
//!   using zero-allocation `ZObject` property traversal, SIMD string/key escaping,
//!   and zero-allocation Schubfach JS number formatting (replacing `z-number`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const simd = @import("simd.zig");
const number_fmt = @import("number_fmt.zig");
const datetime = @import("datetime.zig");
const doc_mod = @import("document.zig");

pub const TomlError = doc_mod.TomlError;
pub const ParseOptions = doc_mod.ParseOptions;
pub const DEFAULT_MAX_DEPTH = doc_mod.DEFAULT_MAX_DEPTH;
const Document = doc_mod.Document;
const Node = doc_mod.Node;

// ============================================================================
// Document -> JSValue (iterative, pre-sized, shape_id-consistent)
// ============================================================================

/// Insert a unique `(key, val)` into a freshly constructed `ZObject` in a single
/// hash lookup, updating `shape_id` to match `ZObject.mixStructuralShape`.
fn insertUniqueProp(obj_box: anytype, key: []const u8, val: JSValue) TomlError!void {
    const o = &obj_box.value;
    const gop = o.properties.getOrPut(o.allocator, key) catch return error.OutOfMemory;
    if (gop.found_existing) {
        gop.value_ptr.value.deinit();
        gop.value_ptr.value = val;
        return;
    }
    const key_copy = o.allocator.dupe(u8, key) catch {
        o.properties.swapRemoveAt(gop.index);
        return error.OutOfMemory;
    };
    gop.key_ptr.* = key_copy;
    gop.value_ptr.* = .{ .value = val };
    if ((o.shape_id & 0x8000_0000) == 0) {
        const seed = @as(u64, o.shape_id) ^ ((@as(u64, gop.index) << 8) | 0b111);
        const h = std.hash.Wyhash.hash(seed, key);
        const folded: u32 = @truncate(h ^ (h >> 32));
        const clean = folded & 0x7FFF_FFFF;
        o.shape_id = if (clean <= 1) clean | 2 else clean;
    }
}

fn scalarNodeToJSValue(doc: *const Document, allocator: Allocator, n: Node) TomlError!JSValue {
    return switch (n.rawTag()) {
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => JSValue.newString(allocator, doc.resolveString(n)) catch return error.OutOfMemory,
        .offset_datetime, .local_datetime, .local_date, .local_time => blk: {
            const dt = n.unpackDateTime();
            var buf: [datetime.MAX_DATETIME_BYTES]u8 = undefined;
            const end = dt.writeRaw(&buf);
            const slice = buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)];
            break :blk JSValue.newString(allocator, slice) catch return error.OutOfMemory;
        },
        else => unreachable,
    };
}

/// Convert a parsed `Document` into an owned `JSValue` object tree iteratively.
pub fn documentToJSValue(doc: *const Document, allocator: Allocator) TomlError!JSValue {
    const Frame = struct {
        is_table: bool,
        src_id: u32,
        cursor: usize,
        dst: JSValue,
    };

    var root_obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
    errdefer root_obj.deinit();

    const root_entries_len = doc.tables[0].entries.items.len;
    if (root_entries_len > 0) {
        root_obj.asObject().value.properties.ensureTotalCapacity(allocator, root_entries_len) catch return error.OutOfMemory;
    }

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .is_table = true, .src_id = 0, .cursor = 0, .dst = root_obj });

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.is_table) {
            const entries = doc.tables[top.src_id].entries.items;
            if (top.cursor >= entries.len) {
                _ = stack.pop();
                continue;
            }
            const e = entries[top.cursor];
            top.cursor += 1;
            const key = doc.resolveKey(e.key);
            const cn = doc.nodes[e.node_idx];
            switch (cn.rawTag()) {
                .table => {
                    const child_tid: u32 = @intCast(cn.payload.u);
                    var child_obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    const clen = doc.tables[child_tid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(allocator, clen) catch {
                            child_obj.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    insertUniqueProp(top.dst.asObject(), key, child_obj) catch |err| {
                        child_obj.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = true, .src_id = child_tid, .cursor = 0, .dst = child_obj });
                },
                .array, .array_of_tables => {
                    const child_aid: u32 = @intCast(cn.payload.u);
                    var child_arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    insertUniqueProp(top.dst.asObject(), key, child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = false, .src_id = child_aid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    var val = try scalarNodeToJSValue(doc, allocator, cn);
                    insertUniqueProp(top.dst.asObject(), key, val) catch |err| {
                        val.deinit();
                        return err;
                    };
                },
            }
        } else {
            const items = doc.arrays[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const child_nid = items[top.cursor];
            top.cursor += 1;
            const cn = doc.nodes[child_nid];
            switch (cn.rawTag()) {
                .table => {
                    const child_tid: u32 = @intCast(cn.payload.u);
                    var child_obj = JSValue.newObject(allocator) catch return error.OutOfMemory;
                    const clen = doc.tables[child_tid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(allocator, clen) catch {
                            child_obj.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    _ = top.dst.asArray().value.push(child_obj) catch {
                        child_obj.deinit();
                        return error.OutOfMemory;
                    };
                    try stack.append(allocator, .{ .is_table = true, .src_id = child_tid, .cursor = 0, .dst = child_obj });
                },
                .array, .array_of_tables => {
                    const child_aid: u32 = @intCast(cn.payload.u);
                    var child_arr = JSValue.newArray(allocator) catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child_arr) catch {
                        child_arr.deinit();
                        return error.OutOfMemory;
                    };
                    try stack.append(allocator, .{ .is_table = false, .src_id = child_aid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    var val = try scalarNodeToJSValue(doc, allocator, cn);
                    _ = top.dst.asArray().value.push(val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        }
    }

    return root_obj;
}

/// Parse TOML 1.0.0 `text` into an owned `JSValue` object tree.
pub fn parse(allocator: Allocator, text: []const u8) TomlError!JSValue {
    return parseWithOptions(allocator, text, .{});
}

/// Parse TOML 1.0.0 `text` into an owned `JSValue` object tree with custom options.
pub fn parseWithOptions(allocator: Allocator, text: []const u8, options: ParseOptions) TomlError!JSValue {
    var doc = try Document.parseWithOptions(allocator, text, options);
    defer doc.deinit();
    return documentToJSValue(&doc, allocator);
}

// ============================================================================
// JSValue -> TOML 1.0.0 Stringify (iterative, zero-alloc ZObject traversal)
// ============================================================================

inline fn isUnserializable(v: JSValue) bool {
    return switch (v.tag()) {
        .undefined, .null, .symbol, .function, .map, .set, .regex, .@"error", .promise => true,
        else => false,
    };
}

inline fn isArrayOfTables(v: JSValue) bool {
    const items = v.asArray().value.toSlice();
    if (items.len == 0) return false;
    for (items) |item| {
        if (!item.isObject()) return false;
    }
    return true;
}

const JSWriter = struct {
    allocator: Allocator,
    out: std.ArrayList(u8),
    seen: std.ArrayList(usize),
    inline_stack: std.ArrayList(InlineFrame),

    inline fn ensure(self: *JSWriter, extra: usize) TomlError![*]u8 {
        try self.out.ensureUnusedCapacity(self.allocator, extra);
        return self.out.items.ptr + self.out.items.len;
    }

    inline fn advanceTo(self: *JSWriter, dst: [*]u8) void {
        self.out.items.len = @intFromPtr(dst) - @intFromPtr(self.out.items.ptr);
    }

    inline fn writeByte(self: *JSWriter, b: u8) TomlError!void {
        const dst = try self.ensure(1);
        dst[0] = b;
        self.advanceTo(dst + 1);
    }

    inline fn writeSlice(self: *JSWriter, s: []const u8) TomlError!void {
        const dst = try self.ensure(s.len);
        if (s.len > 0) @memcpy(dst[0..s.len], s);
        self.advanceTo(dst + s.len);
    }

    inline fn writeKey(self: *JSWriter, key: []const u8) TomlError!void {
        const dst = try self.ensure(key.len * 6 + 2);
        self.advanceTo(simd.writeKeyRaw(dst, key));
    }

    fn writeDottedPath(self: *JSWriter, path: []const []const u8) TomlError!void {
        for (path, 0..) |seg, i| {
            if (i != 0) try self.writeByte('.');
            try self.writeKey(seg);
        }
    }

    inline fn seenContains(self: *const JSWriter, addr: usize) bool {
        for (self.seen.items) |p| {
            if (p == addr) return true;
        }
        return false;
    }

    fn writeScalar(self: *JSWriter, value: JSValue) TomlError!void {
        if (isUnserializable(value)) return TomlError.Unserializable;
        switch (value.unpack()) {
            .boolean => |b| try self.writeSlice(if (b) "true" else "false"),
            .number => |n| {
                const dst = try self.ensure(number_fmt.MAX_NUMBER_BYTES);
                self.advanceTo(number_fmt.writeJsNumber(dst, n));
            },
            .string => |box| {
                const s = box.value.data;
                const dst = try self.ensure(s.len * 6 + 2);
                self.advanceTo(simd.writeQuotedStringRaw(dst, s));
            },
            .date => |box| {
                const iso = box.value.toISOString(self.allocator) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.writeSlice("\"\""),
                };
                defer self.allocator.free(iso);
                const dst = try self.ensure(iso.len * 6 + 2);
                self.advanceTo(simd.writeQuotedStringRaw(dst, iso));
            },
            else => return TomlError.Unserializable,
        }
    }

    const InlineFrame = struct {
        is_object: bool,
        val: JSValue,
        cursor: usize,
        wrote_one: bool,
    };

    fn writeInlineValue(self: *JSWriter, root_val: JSValue) TomlError!void {
        if (isUnserializable(root_val)) return TomlError.Unserializable;
        if (!root_val.isArray() and !root_val.isObject()) {
            return self.writeScalar(root_val);
        }

        self.inline_stack.clearRetainingCapacity();
        const seen_base = self.seen.items.len;
        errdefer self.seen.items.len = seen_base;

        const root_addr = if (root_val.isObject())
            @intFromPtr(root_val.asObject())
        else
            @intFromPtr(root_val.asArray());
        if (self.seenContains(root_addr)) return TomlError.CircularStructure;
        try self.seen.append(self.allocator, root_addr);
        try self.writeByte(if (root_val.isObject()) '{' else '[');
        try self.inline_stack.append(self.allocator, .{
            .is_object = root_val.isObject(),
            .val = root_val,
            .cursor = 0,
            .wrote_one = false,
        });

        while (self.inline_stack.items.len > 0) {
            const top = &self.inline_stack.items[self.inline_stack.items.len - 1];
            if (top.is_object) {
                const o = &top.val.asObject().value;
                const ks = o.properties.keys();
                const vs = o.properties.values();
                var pushed_child = false;
                while (top.cursor < ks.len) {
                    const i = top.cursor;
                    top.cursor += 1;
                    const prop = vs[i];
                    if (!prop.descriptor.enumerable) continue;
                    const key = ks[i];
                    if (key.len > 0 and key[0] == 0) continue;
                    const v = prop.value;
                    if (isUnserializable(v)) continue;

                    if (top.wrote_one) try self.writeSlice(", ");
                    top.wrote_one = true;
                    try self.writeKey(key);
                    try self.writeSlice(" = ");

                    if (v.isObject()) {
                        const addr = @intFromPtr(v.asObject());
                        if (self.seenContains(addr)) return TomlError.CircularStructure;
                        try self.seen.append(self.allocator, addr);
                        try self.writeByte('{');
                        try self.inline_stack.append(self.allocator, .{ .is_object = true, .val = v, .cursor = 0, .wrote_one = false });
                        pushed_child = true;
                        break;
                    } else if (v.isArray()) {
                        const addr = @intFromPtr(v.asArray());
                        if (self.seenContains(addr)) return TomlError.CircularStructure;
                        try self.seen.append(self.allocator, addr);
                        try self.writeByte('[');
                        try self.inline_stack.append(self.allocator, .{ .is_object = false, .val = v, .cursor = 0, .wrote_one = false });
                        pushed_child = true;
                        break;
                    } else {
                        try self.writeScalar(v);
                    }
                }
                if (!pushed_child) {
                    try self.writeByte('}');
                    _ = self.inline_stack.pop();
                    _ = self.seen.pop();
                }
            } else {
                const items = top.val.asArray().value.toSlice();
                var pushed_child = false;
                while (top.cursor < items.len) {
                    const idx = top.cursor;
                    top.cursor += 1;
                    const item = items[idx];
                    if (isUnserializable(item)) return TomlError.Unserializable;
                    if (idx != 0) try self.writeSlice(", ");

                    if (item.isObject()) {
                        const addr = @intFromPtr(item.asObject());
                        if (self.seenContains(addr)) return TomlError.CircularStructure;
                        try self.seen.append(self.allocator, addr);
                        try self.writeByte('{');
                        try self.inline_stack.append(self.allocator, .{ .is_object = true, .val = item, .cursor = 0, .wrote_one = false });
                        pushed_child = true;
                        break;
                    } else if (item.isArray()) {
                        const addr = @intFromPtr(item.asArray());
                        if (self.seenContains(addr)) return TomlError.CircularStructure;
                        try self.seen.append(self.allocator, addr);
                        try self.writeByte('[');
                        try self.inline_stack.append(self.allocator, .{ .is_object = false, .val = item, .cursor = 0, .wrote_one = false });
                        pushed_child = true;
                        break;
                    } else {
                        try self.writeScalar(item);
                    }
                }
                if (!pushed_child) {
                    try self.writeByte(']');
                    _ = self.inline_stack.pop();
                    _ = self.seen.pop();
                }
            }
        }
    }

    fn writeTableDirectKeys(self: *JSWriter, obj: JSValue) TomlError!void {
        const o = &obj.asObject().value;
        const ks = o.properties.keys();
        const vs = o.properties.values();
        for (ks, vs) |key, prop| {
            if (!prop.descriptor.enumerable) continue;
            if (key.len > 0 and key[0] == 0) continue;
            const v = prop.value;
            if (v.isObject()) continue;
            if (v.isArray() and isArrayOfTables(v)) continue;
            if (isUnserializable(v)) continue;
            try self.writeKey(key);
            try self.writeSlice(" = ");
            try self.writeInlineValue(v);
            try self.writeByte('\n');
        }
    }

    const TableFrame = struct {
        obj: JSValue,
        cursor: usize,
        aot_arr: ?JSValue = null,
        aot_idx: usize = 0,
        pushed_path: bool = false,
    };

    fn writeRootObject(self: *JSWriter, root_obj: JSValue) TomlError!void {
        var path: std.ArrayList([]const u8) = .empty;
        defer path.deinit(self.allocator);
        var stack: std.ArrayList(TableFrame) = .empty;
        defer stack.deinit(self.allocator);

        const root_addr = @intFromPtr(root_obj.asObject());
        try self.seen.append(self.allocator, root_addr);
        try self.writeTableDirectKeys(root_obj);
        try stack.append(self.allocator, .{ .obj = root_obj, .cursor = 0 });

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];

            if (top.aot_arr) |arr_val| {
                const items = arr_val.asArray().value.toSlice();
                if (top.aot_idx < items.len) {
                    const elem = items[top.aot_idx];
                    top.aot_idx += 1;
                    const addr = @intFromPtr(elem.asObject());
                    if (self.seenContains(addr)) return TomlError.CircularStructure;
                    try self.seen.append(self.allocator, addr);

                    if (self.out.items.len > 0) try self.writeByte('\n');
                    try self.writeSlice("[[");
                    try self.writeDottedPath(path.items);
                    try self.writeSlice("]]\n");
                    try self.writeTableDirectKeys(elem);

                    try stack.append(self.allocator, .{
                        .obj = elem,
                        .cursor = 0,
                        .pushed_path = false,
                    });
                    continue;
                }
                // Finished all elements of this array-of-tables; pop array from seen and path.
                top.aot_arr = null;
                _ = self.seen.pop();
                _ = path.pop();
            }

            const o = &top.obj.asObject().value;
            const ks = o.properties.keys();
            const vs = o.properties.values();
            var pushed_child = false;
            while (top.cursor < ks.len) {
                const i = top.cursor;
                top.cursor += 1;
                const prop = vs[i];
                if (!prop.descriptor.enumerable) continue;
                const key = ks[i];
                if (key.len > 0 and key[0] == 0) continue;
                const v = prop.value;
                if (v.isObject()) {
                    const addr = @intFromPtr(v.asObject());
                    if (self.seenContains(addr)) return TomlError.CircularStructure;
                    try self.seen.append(self.allocator, addr);
                    try path.append(self.allocator, key);

                    if (self.out.items.len > 0) try self.writeByte('\n');
                    try self.writeByte('[');
                    try self.writeDottedPath(path.items);
                    try self.writeSlice("]\n");
                    try self.writeTableDirectKeys(v);

                    try stack.append(self.allocator, .{
                        .obj = v,
                        .cursor = 0,
                        .pushed_path = true,
                    });
                    pushed_child = true;
                    break;
                } else if (v.isArray() and isArrayOfTables(v)) {
                    const arr_addr = @intFromPtr(v.asArray());
                    if (self.seenContains(arr_addr)) return TomlError.CircularStructure;
                    try self.seen.append(self.allocator, arr_addr);
                    try path.append(self.allocator, key);
                    top.aot_arr = v;
                    top.aot_idx = 0;
                    pushed_child = true;
                    break;
                }
            }

            if (!pushed_child) {
                const done = stack.pop().?;
                _ = self.seen.pop();
                if (done.pushed_path) _ = path.pop();
            }
        }
    }
};

/// Serialize a `JSValue` object to TOML 1.0.0.
/// Top-level value MUST be an object (`Unserializable` otherwise).
pub fn stringify(allocator: Allocator, value: JSValue) TomlError![]u8 {
    if (!value.isObject()) return TomlError.Unserializable;
    var w = JSWriter{
        .allocator = allocator,
        .out = .empty,
        .seen = .empty,
        .inline_stack = .empty,
    };
    defer w.seen.deinit(allocator);
    defer w.inline_stack.deinit(allocator);
    errdefer w.out.deinit(allocator);

    try w.out.ensureTotalCapacity(allocator, 256);
    try w.writeRootObject(value);
    return w.out.toOwnedSlice(allocator);
}

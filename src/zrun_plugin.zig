//! z-run Plugin C-ABI v1 adapter for `z-toml`.
//!
//! Exports `zrun_plugin_toml_init(engine)` so any host linked against
//! `libzrun-core.a` can link `libztoml.a` (zero `z-value`/`z-interpreter`
//! dependency) and expose the native SIMD TOML 1.0.0 `TOML` global:
//!   - `TOML.parse(text)`
//!   - `TOML.stringify(object)`
//!   - `TOML.validate(text)`
const std = @import("std");
const Allocator = std.mem.Allocator;
const doc_mod = @import("document.zig");
const simd = @import("simd.zig");
const number_fmt = @import("number_fmt.zig");
const datetime = @import("datetime.zig");
const Document = doc_mod.Document;
const Node = doc_mod.Node;

// ---------------------------------------------------------------------------
// Minimal z-run Plugin C-ABI v1 extern declarations (matches include/zrun.h)
// ---------------------------------------------------------------------------

pub const ZRunEngine = opaque {};
pub const ZRunValue = u64;
pub const ZRunNativeFn = *const fn (
    engine: *ZRunEngine,
    user_ctx: ?*anyopaque,
    this_val: ZRunValue,
    args: [*]const ZRunValue,
    argc: usize,
) callconv(.c) ZRunValue;

extern fn zrun_abi_version() callconv(.c) u32;
extern fn zrun_new_function(engine: *ZRunEngine, name_ptr: [*]const u8, name_len: usize, arity: u16, fn_ptr: ZRunNativeFn, user_ctx: ?*anyopaque) callconv(.c) ZRunValue;
extern fn zrun_define_global(engine: *ZRunEngine, name_ptr: [*]const u8, name_len: usize, val: ZRunValue) callconv(.c) c_int;

extern fn zrun_val_undefined() callconv(.c) ZRunValue;
extern fn zrun_val_bool(b: bool) callconv(.c) ZRunValue;
extern fn zrun_val_number(n: f64) callconv(.c) ZRunValue;
extern fn zrun_val_is_number(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_as_number(v: ZRunValue) callconv(.c) f64;
extern fn zrun_val_is_bool(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_as_bool(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_undefined(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_null(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_object(v: ZRunValue) callconv(.c) bool;
extern fn zrun_val_is_array(v: ZRunValue) callconv(.c) bool;

extern fn zrun_string_slice(v: ZRunValue, out_len: *usize) callconv(.c) ?[*]const u8;
extern fn zrun_new_string(engine: *ZRunEngine, ptr: [*]const u8, len: usize) callconv(.c) ZRunValue;

extern fn zrun_new_object(engine: *ZRunEngine) callconv(.c) ZRunValue;
extern fn zrun_set_prop(engine: *ZRunEngine, obj: ZRunValue, key_ptr: [*]const u8, key_len: usize, val: ZRunValue) callconv(.c) c_int;
extern fn zrun_get_prop(engine: *ZRunEngine, obj: ZRunValue, key_ptr: [*]const u8, key_len: usize) callconv(.c) ZRunValue;
extern fn zrun_object_keys(engine: *ZRunEngine, obj: ZRunValue) callconv(.c) ZRunValue;
extern fn zrun_new_array(engine: *ZRunEngine) callconv(.c) ZRunValue;
extern fn zrun_array_len(arr: ZRunValue) callconv(.c) usize;
extern fn zrun_array_get(arr: ZRunValue, index: usize) callconv(.c) ZRunValue;
extern fn zrun_array_push(engine: *ZRunEngine, arr: ZRunValue, val: ZRunValue) callconv(.c) c_int;

extern fn zrun_throw_type_error(engine: *ZRunEngine, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) ZRunValue;
extern fn zrun_throw_error(engine: *ZRunEngine, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) ZRunValue;

inline fn asString(v: ZRunValue) ?[]const u8 {
    var len: usize = 0;
    const ptr = zrun_string_slice(v, &len) orelse return null;
    return ptr[0..len];
}

inline fn throwType(engine: *ZRunEngine, msg: []const u8) ZRunValue {
    return zrun_throw_type_error(engine, msg.ptr, msg.len);
}

inline fn throwErr(engine: *ZRunEngine, msg: []const u8) ZRunValue {
    return zrun_throw_error(engine, msg.ptr, msg.len);
}

// ---------------------------------------------------------------------------
// Document -> ZRunValue (iterative, zero z-value dependency)
// ---------------------------------------------------------------------------

fn scalarToZRun(engine: *ZRunEngine, doc: *const Document, n: Node) ZRunValue {
    return switch (n.rawTag()) {
        .bool_false => zrun_val_bool(false),
        .bool_true => zrun_val_bool(true),
        .int => zrun_val_number(@floatFromInt(n.payload.i)),
        .float => zrun_val_number(n.payload.f),
        .string => blk: {
            const s = doc.resolveString(n);
            break :blk zrun_new_string(engine, s.ptr, s.len);
        },
        .offset_datetime, .local_datetime, .local_date, .local_time => blk: {
            const dt = n.unpackDateTime();
            var buf: [datetime.MAX_DATETIME_BYTES]u8 = undefined;
            const end = dt.writeRaw(&buf);
            const len = @intFromPtr(end) - @intFromPtr(&buf);
            break :blk zrun_new_string(engine, &buf, len);
        },
        else => zrun_val_undefined(),
    };
}

fn documentToZRun(engine: *ZRunEngine, doc: *const Document, allocator: Allocator) !ZRunValue {
    const Frame = struct {
        is_table: bool,
        src_id: u32,
        cursor: usize,
        dst: ZRunValue,
    };

    const root_obj = zrun_new_object(engine);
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
                    const child = zrun_new_object(engine);
                    _ = zrun_set_prop(engine, top.dst, key.ptr, key.len, child);
                    try stack.append(allocator, .{ .is_table = true, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                .array, .array_of_tables => {
                    const child = zrun_new_array(engine);
                    _ = zrun_set_prop(engine, top.dst, key.ptr, key.len, child);
                    try stack.append(allocator, .{ .is_table = false, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                else => {
                    _ = zrun_set_prop(engine, top.dst, key.ptr, key.len, scalarToZRun(engine, doc, cn));
                },
            }
        } else {
            const items = doc.arrays[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const cn = doc.nodes[items[top.cursor]];
            top.cursor += 1;
            switch (cn.rawTag()) {
                .table => {
                    const child = zrun_new_object(engine);
                    _ = zrun_array_push(engine, top.dst, child);
                    try stack.append(allocator, .{ .is_table = true, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                .array, .array_of_tables => {
                    const child = zrun_new_array(engine);
                    _ = zrun_array_push(engine, top.dst, child);
                    try stack.append(allocator, .{ .is_table = false, .src_id = @intCast(cn.payload.u), .cursor = 0, .dst = child });
                },
                else => {
                    _ = zrun_array_push(engine, top.dst, scalarToZRun(engine, doc, cn));
                },
            }
        }
    }
    return root_obj;
}

// ---------------------------------------------------------------------------
// ZRunValue -> TOML 1.0.0 serializer
// ---------------------------------------------------------------------------

const StringifyError = error{ OutOfMemory, Unserializable, DepthExceeded };
const max_depth: usize = 64;

const Writer = struct {
    engine: *ZRunEngine,
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    path: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Writer) void {
        self.out.deinit(self.gpa);
        self.path.deinit(self.gpa);
    }

    fn writeSlice(self: *Writer, s: []const u8) StringifyError!void {
        try self.out.appendSlice(self.gpa, s);
    }

    fn writeByte(self: *Writer, b: u8) StringifyError!void {
        try self.out.append(self.gpa, b);
    }

    fn writeKey(self: *Writer, key: []const u8) StringifyError!void {
        try self.out.ensureUnusedCapacity(self.gpa, key.len * 6 + 2);
        const dst = self.out.items.ptr + self.out.items.len;
        const end = simd.writeKeyRaw(dst, key);
        self.out.items.len += @intFromPtr(end) - @intFromPtr(dst);
    }

    fn writeQuoted(self: *Writer, s: []const u8) StringifyError!void {
        try self.out.ensureUnusedCapacity(self.gpa, s.len * 6 + 2);
        const dst = self.out.items.ptr + self.out.items.len;
        const end = simd.writeQuotedStringRaw(dst, s);
        self.out.items.len += @intFromPtr(end) - @intFromPtr(dst);
    }

    fn writeDottedPath(self: *Writer) StringifyError!void {
        for (self.path.items, 0..) |seg, i| {
            if (i != 0) try self.writeByte('.');
            try self.writeKey(seg);
        }
    }

    fn writeScalar(self: *Writer, v: ZRunValue) StringifyError!void {
        if (zrun_val_is_bool(v)) return self.writeSlice(if (zrun_val_as_bool(v)) "true" else "false");
        if (zrun_val_is_number(v)) {
            try self.out.ensureUnusedCapacity(self.gpa, number_fmt.MAX_NUMBER_BYTES);
            const dst = self.out.items.ptr + self.out.items.len;
            const end = number_fmt.writeJsNumber(dst, zrun_val_as_number(v));
            self.out.items.len += @intFromPtr(end) - @intFromPtr(dst);
            return;
        }
        if (asString(v)) |s| return self.writeQuoted(s);
        return error.Unserializable;
    }

    fn writeInline(self: *Writer, v: ZRunValue, depth: usize) StringifyError!void {
        if (depth > max_depth) return error.DepthExceeded;
        if (zrun_val_is_array(v)) {
            try self.writeByte('[');
            const len = zrun_array_len(v);
            for (0..len) |i| {
                if (i != 0) try self.writeSlice(", ");
                try self.writeInline(zrun_array_get(v, i), depth + 1);
            }
            return self.writeByte(']');
        }
        if (zrun_val_is_object(v)) {
            try self.writeByte('{');
            const keys = zrun_object_keys(self.engine, v);
            var wrote = false;
            for (0..zrun_array_len(keys)) |i| {
                const k = asString(zrun_array_get(keys, i)) orelse continue;
                const prop = zrun_get_prop(self.engine, v, k.ptr, k.len);
                if (zrun_val_is_undefined(prop) or zrun_val_is_null(prop)) continue;
                if (wrote) try self.writeSlice(", ");
                wrote = true;
                try self.writeKey(k);
                try self.writeSlice(" = ");
                try self.writeInline(prop, depth + 1);
            }
            return self.writeByte('}');
        }
        return self.writeScalar(v);
    }

    fn isArrayOfTables(v: ZRunValue) bool {
        if (!zrun_val_is_array(v)) return false;
        const len = zrun_array_len(v);
        if (len == 0) return false;
        for (0..len) |i| {
            if (!zrun_val_is_object(zrun_array_get(v, i))) return false;
        }
        return true;
    }

    fn writeTable(self: *Writer, obj: ZRunValue, depth: usize) StringifyError!void {
        if (depth > max_depth) return error.DepthExceeded;
        const keys = zrun_object_keys(self.engine, obj);
        const klen = zrun_array_len(keys);

        // Pass 1: direct key/value pairs.
        for (0..klen) |i| {
            const k = asString(zrun_array_get(keys, i)) orelse continue;
            const v = zrun_get_prop(self.engine, obj, k.ptr, k.len);
            if (zrun_val_is_undefined(v) or zrun_val_is_null(v)) continue;
            if (zrun_val_is_object(v) or isArrayOfTables(v)) continue;
            try self.writeKey(k);
            try self.writeSlice(" = ");
            try self.writeInline(v, depth + 1);
            try self.writeByte('\n');
        }

        // Pass 2: sub-tables and arrays of tables.
        for (0..klen) |i| {
            const k = asString(zrun_array_get(keys, i)) orelse continue;
            const v = zrun_get_prop(self.engine, obj, k.ptr, k.len);
            if (zrun_val_is_object(v)) {
                try self.path.append(self.gpa, k);
                defer _ = self.path.pop();
                if (self.out.items.len > 0) try self.writeByte('\n');
                try self.writeByte('[');
                try self.writeDottedPath();
                try self.writeSlice("]\n");
                try self.writeTable(v, depth + 1);
            } else if (isArrayOfTables(v)) {
                try self.path.append(self.gpa, k);
                defer _ = self.path.pop();
                for (0..zrun_array_len(v)) |j| {
                    if (self.out.items.len > 0) try self.writeByte('\n');
                    try self.writeSlice("[[");
                    try self.writeDottedPath();
                    try self.writeSlice("]]\n");
                    try self.writeTable(zrun_array_get(v, j), depth + 1);
                }
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Exported JS callbacks: TOML.parse, TOML.stringify, TOML.validate
// ---------------------------------------------------------------------------

fn tomlParseFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    if (argc == 0) return throwType(engine, "TOML.parse: expected string");
    const input = asString(args[0]) orelse return throwType(engine, "TOML.parse: expected string");
    const gpa = std.heap.smp_allocator;
    var doc = Document.parse(gpa, input) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "TOML.parse: {t}", .{err}) catch "TOML.parse: syntax error";
        return throwErr(engine, msg);
    };
    defer doc.deinit();
    return documentToZRun(engine, &doc, gpa) catch return throwErr(engine, "TOML.parse: out of memory");
}

fn tomlStringifyFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    const val = if (argc > 0) args[0] else zrun_val_undefined();
    if (!zrun_val_is_object(val)) return throwType(engine, "TOML.stringify: top-level value must be an object");
    var w: Writer = .{ .engine = engine, .gpa = std.heap.smp_allocator };
    defer w.deinit();
    w.writeTable(val, 0) catch |err| {
        var msg_buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "TOML.stringify: {t}", .{err}) catch "TOML.stringify: error";
        return throwErr(engine, msg);
    };
    return zrun_new_string(engine, w.out.items.ptr, w.out.items.len);
}

fn tomlValidateFn(engine: *ZRunEngine, _: ?*anyopaque, _: ZRunValue, args: [*]const ZRunValue, argc: usize) callconv(.c) ZRunValue {
    if (argc == 0) return throwType(engine, "TOML.validate: expected string");
    const input = asString(args[0]) orelse return throwType(engine, "TOML.validate: expected string");
    const ok = if (doc_mod.validate(std.heap.smp_allocator, input)) |_| true else |_| false;
    return zrun_val_bool(ok);
}

/// Plugin entry point: registers `globalThis.TOML` on `engine`.
/// Returns 0 on success, non-zero on ABI mismatch or registration error.
pub export fn zrun_plugin_toml_init(engine: *ZRunEngine) callconv(.c) c_int {
    if (zrun_abi_version() != 1) return -1;

    const toml_obj = zrun_new_object(engine);
    if (!zrun_val_is_object(toml_obj)) return 1;

    const parse_fn = zrun_new_function(engine, "parse", 5, 1, tomlParseFn, null);
    const stringify_fn = zrun_new_function(engine, "stringify", 9, 1, tomlStringifyFn, null);
    const validate_fn = zrun_new_function(engine, "validate", 8, 1, tomlValidateFn, null);

    if (zrun_set_prop(engine, toml_obj, "parse", 5, parse_fn) != 0) return 1;
    if (zrun_set_prop(engine, toml_obj, "stringify", 9, stringify_fn) != 0) return 1;
    if (zrun_set_prop(engine, toml_obj, "validate", 8, validate_fn) != 0) return 1;

    return zrun_define_global(engine, "TOML", 4, toml_obj);
}

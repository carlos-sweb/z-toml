//! Zero-libc, agnostic C-ABI v1 for libztoml (TOML 1.0.0).
const std = @import("std");
const ztoml = @import("ztoml.zig");
const Document = ztoml.Document;
const Value = ztoml.Value;

const alloc = std.heap.smp_allocator;

pub const INVALID_INDEX: usize = std.math.maxInt(usize);
pub const INVALID_TAG: u32 = std.math.maxInt(u32);

pub const ZTomlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

pub const ZTomlErrorInfo = extern struct {
    code: u32,
    name: [*:0]const u8,
    message: [*:0]const u8,
    offset: usize,
    line: u32,
    column: u32,
};

const LastErrorState = struct {
    diag: ztoml.Diagnostic = .{},
    msg_buf: [256]u8 = @splat(0),

    fn clear(self: *LastErrorState) void {
        self.diag = .{};
        self.msg_buf[0] = 0;
    }

    fn set(self: *LastErrorState, diag: ztoml.Diagnostic) void {
        self.diag = diag;
        _ = diag.formatMessage(&self.msg_buf);
    }

    fn setCode(self: *LastErrorState, code: ztoml.ErrorCode) void {
        self.set(.{ .code = code });
    }
};

threadlocal var last_err: LastErrorState = .{};

pub const ZTomlDateTime = extern struct {
    kind: u8,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    frac_digits: u8,
    is_utc_z: bool,
    year: u16,
    offset_minutes: i16,
    nanosecond: u32,
};

comptime {
    std.debug.assert(@sizeOf(ZTomlDateTime) == 16);
}

const empty_str: ZTomlStr = .{ .ptr = "", .len = 0 };
const null_str: ZTomlStr = .{ .ptr = null, .len = 0 };

inline fn toStr(s: []const u8) ZTomlStr {
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

inline fn tagCode(t: ztoml.Tag) u32 {
    return switch (t) {
        .bool_false, .bool_true => 0,
        .int => 1,
        .float => 2,
        .string => 3,
        .offset_datetime => 4,
        .local_datetime => 5,
        .local_date => 6,
        .local_time => 7,
        .array, .array_of_tables => 8,
        .table => 9,
    };
}

pub export fn ztoml_abi_version() callconv(.c) u32 {
    return ztoml.abi_version;
}

pub export fn ztoml_version() callconv(.c) [*:0]const u8 {
    return ztoml.version;
}

pub export fn ztoml_last_error_code() callconv(.c) u32 {
    return @backingInt(last_err.diag.code);
}

pub export fn ztoml_error_name(code: u32) callconv(.c) [*:0]const u8 {
    return ztoml.diagnostic.errorNameFromCode(code).ptr;
}

pub export fn ztoml_last_error_message() callconv(.c) [*:0]const u8 {
    return @ptrCast(&last_err.msg_buf[0]);
}

pub export fn ztoml_last_error_info(out: ?*ZTomlErrorInfo) callconv(.c) bool {
    const dst = out orelse return false;
    const d = last_err.diag;
    dst.* = .{
        .code = @backingInt(d.code),
        .name = d.code.name().ptr,
        .message = @ptrCast(&last_err.msg_buf[0]),
        .offset = d.offset,
        .line = d.line,
        .column = d.column,
    };
    return d.code != .ok;
}

pub export fn ztoml_validate(input: ?[*]const u8, input_len: usize) callconv(.c) bool {
    last_err.clear();
    if (input == null and input_len > 0) {
        last_err.setCode(.invalid_argument);
        return false;
    }
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    var diag: ztoml.Diagnostic = .{};
    ztoml.validateWithOptions(alloc, slice, .{ .diagnostic = &diag }) catch |err| {
        if (diag.code == .ok) diag = .{ .code = ztoml.errorToCode(err) };
        last_err.set(diag);
        return false;
    };
    return true;
}

pub export fn ztoml_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*Document {
    return ztoml_parse_opts(input, input_len, 0);
}

pub export fn ztoml_parse_opts(
    input: ?[*]const u8,
    input_len: usize,
    max_depth: u32,
) callconv(.c) ?*Document {
    last_err.clear();
    if (input == null and input_len > 0) {
        last_err.setCode(.invalid_argument);
        return null;
    }
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    var diag: ztoml.Diagnostic = .{};
    const opts: ztoml.ParseOptions = .{
        .max_depth = if (max_depth == 0) ztoml.DEFAULT_MAX_DEPTH else max_depth,
        .diagnostic = &diag,
    };
    const doc_ptr = alloc.create(Document) catch {
        last_err.setCode(.out_of_memory);
        return null;
    };
    doc_ptr.* = Document.parseWithOptions(alloc, slice, opts) catch |err| {
        alloc.destroy(doc_ptr);
        if (diag.code == .ok) diag = .{ .code = ztoml.errorToCode(err) };
        last_err.set(diag);
        return null;
    };
    return doc_ptr;
}

pub export fn ztoml_free(doc: ?*Document) callconv(.c) void {
    const d = doc orelse return;
    d.deinit();
    alloc.destroy(d);
}

pub export fn ztoml_stringify(doc: ?*const Document) callconv(.c) ZTomlStr {
    last_err.clear();
    const d = doc orelse {
        last_err.setCode(.invalid_argument);
        return null_str;
    };
    const s = d.stringify(alloc) catch |err| {
        last_err.setCode(ztoml.errorToCode(err));
        return null_str;
    };
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn ztoml_string_free(s: ZTomlStr) callconv(.c) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    alloc.free(p[0..s.len]);
}

pub export fn ztoml_doc_root(doc: ?*const Document) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (d.nodes.len == 0) return INVALID_INDEX;
    return 0;
}

pub export fn ztoml_node_tag(doc: ?*const Document, idx: usize) callconv(.c) u32 {
    const d = doc orelse return INVALID_TAG;
    if (idx >= d.nodes.len) return INVALID_TAG;
    return tagCode(d.nodes[idx].rawTag());
}

pub export fn ztoml_node_bool(doc: ?*const Document, idx: usize) callconv(.c) bool {
    const d = doc orelse return false;
    if (idx >= d.nodes.len) return false;
    return d.nodes[idx].rawTag() == .bool_true;
}

pub export fn ztoml_node_i64(doc: ?*const Document, idx: usize) callconv(.c) i64 {
    const d = doc orelse return 0;
    if (idx >= d.nodes.len) return 0;
    const n = d.nodes[idx];
    return if (n.rawTag() == .int) n.payload.i else 0;
}

pub export fn ztoml_node_f64(doc: ?*const Document, idx: usize) callconv(.c) f64 {
    const d = doc orelse return 0.0;
    if (idx >= d.nodes.len) return 0.0;
    const n = d.nodes[idx];
    return switch (n.rawTag()) {
        .float => n.payload.f,
        .int => @floatFromInt(n.payload.i),
        else => 0.0,
    };
}

pub export fn ztoml_node_str(doc: ?*const Document, idx: usize) callconv(.c) ZTomlStr {
    const d = doc orelse return null_str;
    if (idx >= d.nodes.len) return null_str;
    const n = d.nodes[idx];
    if (n.rawTag() != .string) return null_str;
    return toStr(d.resolveString(n));
}

pub export fn ztoml_node_datetime(
    doc: ?*const Document,
    idx: usize,
    out: ?*ZTomlDateTime,
) callconv(.c) bool {
    const d = doc orelse return false;
    const dst = out orelse return false;
    if (idx >= d.nodes.len) return false;
    const n = d.nodes[idx];
    switch (n.rawTag()) {
        .offset_datetime, .local_datetime, .local_date, .local_time => {},
        else => return false,
    }
    const dt = n.unpackDateTime();
    dst.* = .{
        .kind = @backingInt(dt.kind),
        .month = dt.month,
        .day = dt.day,
        .hour = dt.hour,
        .minute = dt.minute,
        .second = dt.second,
        .frac_digits = dt.frac_digits,
        .is_utc_z = dt.is_utc_z,
        .year = dt.year,
        .offset_minutes = dt.offset_minutes,
        .nanosecond = dt.nanosecond,
    };
    return true;
}

pub export fn ztoml_node_len(doc: ?*const Document, idx: usize) callconv(.c) usize {
    const d = doc orelse return 0;
    if (idx >= d.nodes.len) return 0;
    const v: Value = .{ .doc = d, .idx = @intCast(idx) };
    return v.len();
}

pub export fn ztoml_array_at(doc: ?*const Document, arr_idx: usize, elem_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (arr_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[arr_idx];
    if (n.rawTag() != .array and n.rawTag() != .array_of_tables) return INVALID_INDEX;
    const items = d.arrays[@intCast(n.payload.u)].items.items;
    if (elem_idx >= items.len) return INVALID_INDEX;
    return items[elem_idx];
}

pub export fn ztoml_table_key_at(doc: ?*const Document, tbl_idx: usize, entry_idx: usize) callconv(.c) ZTomlStr {
    const d = doc orelse return null_str;
    if (tbl_idx >= d.nodes.len) return null_str;
    const n = d.nodes[tbl_idx];
    if (n.rawTag() != .table) return null_str;
    const entries = d.tables[@intCast(n.payload.u)].entries.items;
    if (entry_idx >= entries.len) return null_str;
    return toStr(d.resolveKey(entries[entry_idx].key));
}

pub export fn ztoml_table_val_at(doc: ?*const Document, tbl_idx: usize, entry_idx: usize) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (tbl_idx >= d.nodes.len) return INVALID_INDEX;
    const n = d.nodes[tbl_idx];
    if (n.rawTag() != .table) return INVALID_INDEX;
    const entries = d.tables[@intCast(n.payload.u)].entries.items;
    if (entry_idx >= entries.len) return INVALID_INDEX;
    return entries[entry_idx].node_idx;
}

pub export fn ztoml_table_get(
    doc: ?*const Document,
    tbl_idx: usize,
    key: ?[*]const u8,
    key_len: usize,
) callconv(.c) usize {
    const d = doc orelse return INVALID_INDEX;
    if (tbl_idx >= d.nodes.len) return INVALID_INDEX;
    if (key == null and key_len > 0) return INVALID_INDEX;
    const key_slice: []const u8 = if (key) |p| p[0..key_len] else "";
    const v: Value = .{ .doc = d, .idx = @intCast(tbl_idx) };
    const found = v.get(key_slice) orelse return INVALID_INDEX;
    return found.idx;
}

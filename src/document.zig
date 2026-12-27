//! Arena-backed TOML 1.0.0 Document parser, validator, and serializer.
//!
//! Architecture:
//! - Single `std.heap.ArenaAllocator` owns the padded backing copy, unescaped
//!   string buffer, flat 16-byte `Node` pool, table/array pools, and lazy hash
//!   indices. `Document.deinit()` frees everything in O(1).
//! - All 4 TOML 1.0.0 native temporal types (`OffsetDateTime`, `LocalDateTime`,
//!   `LocalDate`, `LocalTime`) pack losslessly into a 16-byte `Node`.
//! - Hybrid table storage: inline linear scan with length+hash prefilter for
//!   tables with `<= 16` entries, lazily upgrading to an open-addressing hash
//!   table (`<= 50%` load factor) for larger tables (eliminating O(N^2) blowups
//!   on large tables while avoiding hash overhead on small config tables).
//! - Iterative container parsing and serialization (`labeled switch` + explicit
//!   stacks) with configurable `max_depth` (`DEFAULT_MAX_DEPTH = 1024`).
//! - 100% TOML 1.0.0 spec compliant: strict table/key redefinition state
//!   machine, all 4 string forms, strict control-character & UTF-8 validation,
//!   space-separated datetimes, strict numbers (`i64`/`f64`), and zero-alloc
//!   SIMD + Schubfach/Eisel-Lemire numeric formatting.

const std = @import("std");
const Allocator = std.mem.Allocator;
const simd = @import("simd.zig");
const number_parse = @import("number_parse.zig");
const number_fmt = @import("number_fmt.zig");
const datetime = @import("datetime.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;

pub const DateTime = datetime.DateTime;
pub const DateTimeKind = datetime.DateTimeKind;

/// Errors reported while parsing, validating, or serializing TOML documents.
pub const TomlError = error{
    UnexpectedToken,
    UnexpectedEnd,
    UnterminatedString,
    InvalidEscape,
    InvalidNumber,
    InvalidDateTime,
    InvalidUtf8,
    DuplicateKey,
    DepthExceeded,
    UnsupportedFeature,
    Unserializable,
    CircularStructure,
    OutOfMemory,
};

/// Default maximum nesting depth for arrays, inline tables, and nested tables.
pub const DEFAULT_MAX_DEPTH: u32 = 1024;

/// Options controlling TOML parsing and validation.
pub const ParseOptions = struct {
    max_depth: u32 = DEFAULT_MAX_DEPTH,
    /// Optional out-parameter populated only when parsing/validation fails
    /// (zero overhead on the success hot path).
    diagnostic: ?*Diagnostic = null,
};

pub fn errorToCode(err: TomlError) ErrorCode {
    return switch (err) {
        TomlError.UnexpectedToken => .unexpected_token,
        TomlError.UnexpectedEnd => .unexpected_end,
        TomlError.UnterminatedString => .unterminated_string,
        TomlError.InvalidEscape => .invalid_escape,
        TomlError.InvalidNumber => .invalid_number,
        TomlError.InvalidDateTime => .invalid_datetime,
        TomlError.InvalidUtf8 => .invalid_utf8,
        TomlError.DuplicateKey => .duplicate_key,
        TomlError.DepthExceeded => .depth_exceeded,
        TomlError.UnsupportedFeature => .unsupported_feature,
        TomlError.Unserializable => .unserializable,
        TomlError.CircularStructure => .circular_structure,
        TomlError.OutOfMemory => .out_of_memory,
    };
}

/// Internal 4-bit node tag stored in `Node.meta[3:0]`.
pub const Tag = enum(u4) {
    bool_false = 0,
    bool_true = 1,
    int = 2,
    float = 3,
    string = 4,
    offset_datetime = 5,
    local_datetime = 6,
    local_date = 7,
    local_time = 8,
    array = 9,
    array_of_tables = 10,
    table = 11,
};

/// Ergonomic public value kind returned by `Value.tag()`.
pub const ValueTag = enum {
    bool,
    int,
    float,
    string,
    offset_datetime,
    local_datetime,
    local_date,
    local_time,
    array,
    table,
};

/// Compact 16-byte DOM node.
pub const Node = extern struct {
    meta: u64,
    payload: extern union {
        u: u64,
        i: i64,
        f: f64,
    },

    pub inline fn rawTag(self: Node) Tag {
        return @fromBackingInt(@intCast(@as(u4, @truncate(self.meta & 0xF))));
    }

    pub inline fn makeBool(b: bool) Node {
        return .{
            .meta = @backingInt(if (b) Tag.bool_true else Tag.bool_false),
            .payload = .{ .u = 0 },
        };
    }

    pub inline fn makeInt(v: i64) Node {
        return .{
            .meta = @backingInt(Tag.int),
            .payload = .{ .i = v },
        };
    }

    pub inline fn makeFloat(v: f64) Node {
        return .{
            .meta = @backingInt(Tag.float),
            .payload = .{ .f = v },
        };
    }

    pub inline fn makeString(offset: u64, len: u32, in_str_buf: bool, clean: bool) Node {
        const flags: u64 = @as(u64, @backingInt(Tag.string)) |
            (@as(u64, @intFromBool(clean)) << 4) |
            (@as(u64, @intFromBool(in_str_buf)) << 5) |
            (@as(u64, len) << 32);
        return .{
            .meta = flags,
            .payload = .{ .u = offset },
        };
    }

    pub inline fn stringLen(self: Node) usize {
        return @intCast(self.meta >> 32);
    }

    pub inline fn stringIsClean(self: Node) bool {
        return ((self.meta >> 4) & 1) != 0;
    }

    pub inline fn stringInStrBuf(self: Node) bool {
        return ((self.meta >> 5) & 1) != 0;
    }

    pub inline fn makeDateTime(dt: DateTime) Node {
        const t: Tag = switch (dt.kind) {
            .offset_datetime => .offset_datetime,
            .local_datetime => .local_datetime,
            .local_date => .local_date,
            .local_time => .local_time,
        };
        return .{
            .meta = @as(u64, @backingInt(t)) | dt.packMetaUpper(),
            .payload = .{ .u = dt.nanosecond },
        };
    }

    pub inline fn unpackDateTime(self: Node) DateTime {
        const kind: DateTimeKind = switch (self.rawTag()) {
            .offset_datetime => .offset_datetime,
            .local_datetime => .local_datetime,
            .local_date => .local_date,
            .local_time => .local_time,
            else => unreachable,
        };
        return DateTime.unpack(kind, self.meta, self.payload.u);
    }

    pub inline fn makeArray(array_id: u32, is_aot: bool) Node {
        return .{
            .meta = @backingInt(if (is_aot) Tag.array_of_tables else Tag.array),
            .payload = .{ .u = array_id },
        };
    }

    pub inline fn makeTable(table_id: u32) Node {
        return .{
            .meta = @backingInt(Tag.table),
            .payload = .{ .u = table_id },
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 16);
}

/// Reference to a key's decoded UTF-8 bytes in either `backing` or `str_buf`.
pub const KeyRef = struct {
    offset: u32,
    len: u32,
    in_str_buf: bool,
    is_bare: bool,
};

pub const TableEntry = struct {
    key: KeyRef,
    hash: u32,
    node_idx: u32,
};

/// TOML 1.0.0 table definition state for strict redefinition enforcement.
const TableState = enum(u3) {
    root,
    implicit_super,
    explicit_header,
    dotted_defined,
    sealed,
};

const HASH_THRESHOLD: usize = 16;

pub const TableData = struct {
    entries: std.ArrayList(TableEntry) = .empty,
    /// Open-addressing hash table storing `entry_idx + 1` (0 = empty).
    /// Lazily allocated only when `entries.items.len > HASH_THRESHOLD`.
    buckets: []u32 = &.{},
    state: TableState = .root,
    /// True if any entry is a `.table`, `.array_of_tables`, or `.array` (which might be AoT).
    has_nested: bool = false,
    /// Scope table_id that created a `.dotted_defined` table.
    owner_scope: u32 = 0,
    depth: u32 = 0,
};

pub const ArrayData = struct {
    items: std.ArrayList(u32) = .empty,
};

inline fn hashKey(bytes: []const u8) u32 {
    var h: u64 = 0x517cc1b727220a95 ^ bytes.len;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        const w = std.mem.readInt(u64, bytes[i..][0..8], .little);
        h = (std.math.rotl(u64, h, 5) ^ w) *% 0x517cc1b727220a95;
    }
    while (i < bytes.len) : (i += 1) {
        h = (std.math.rotl(u64, h, 5) ^ bytes[i]) *% 0x517cc1b727220a95;
    }
    return @truncate(h ^ (h >> 32));
}

/// Arena-backed parsed TOML 1.0.0 document.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    backing: []const u8,
    str_buf: []const u8,
    nodes: []const Node,
    tables: []const TableData,
    arrays: []const ArrayData,

    /// Parse a TOML 1.0.0 document with default options (`DEFAULT_MAX_DEPTH`).
    pub fn parse(allocator: Allocator, input: []const u8) TomlError!Document {
        return parseWithOptions(allocator, input, .{});
    }

    /// Parse a TOML 1.0.0 document with custom `ParseOptions`.
    pub fn parseWithOptions(allocator: Allocator, input: []const u8, options: ParseOptions) TomlError!Document {
        if (options.diagnostic) |d| d.* = .{};

        if (input.len > std.math.maxInt(u32) - simd.PAD_BYTES) {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        }

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        // Copy input into arena with 32 bytes of trailing zero padding so
        // every SIMD 32-byte load at `pos <= input.len` is in-bounds.
        const padded_len = std.math.add(usize, input.len, simd.PAD_BYTES) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };
        const padded = aa.alloc(u8, padded_len) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };
        if (input.len > 0) @memcpy(padded[0..input.len], input);
        @memset(padded[input.len..padded_len], 0);

        var parser = Parser{
            .aa = aa,
            .backing = padded[0..input.len],
            .ptr = padded.ptr,
            .len = input.len,
            .pos = 0,
            .max_depth = options.max_depth,
            .str_buf = .empty,
            .nodes = .empty,
            .tables = .empty,
            .arrays = .empty,
            .frames = .empty,
            .seg_overflow = .empty,
        };

        // Pre-size pools conservatively to minimize arena reallocations.
        const est_nodes = @max(@as(usize, 16), input.len / 24);
        const est_tables = @max(@as(usize, 4), input.len / 128);
        parser.nodes.ensureTotalCapacity(aa, est_nodes) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };
        parser.tables.ensureTotalCapacity(aa, est_tables) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };

        // Node 0 = root table (table_id 0).
        parser.tables.append(aa, .{ .state = .root, .owner_scope = 0, .depth = 0 }) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };
        parser.nodes.append(aa, Node.makeTable(0)) catch {
            if (options.diagnostic) |d| d.* = Diagnostic.fromErrorCode(.out_of_memory, null, 0);
            return TomlError.OutOfMemory;
        };

        parser.parseDocument() catch |err| {
            if (options.diagnostic) |d| {
                d.* = Diagnostic.fromErrorCode(errorToCode(err), input, parser.pos);
            }
            return err;
        };

        return .{
            .arena = arena,
            .backing = parser.backing,
            .str_buf = parser.str_buf.items,
            .nodes = parser.nodes.items,
            .tables = parser.tables.items,
            .arrays = parser.arrays.items,
        };
    }

    /// Release all memory owned by this document in O(1).
    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Return the root table `Value`.
    pub inline fn root(self: *const Document) Value {
        return .{ .doc = self, .idx = 0 };
    }

    /// Resolve a `KeyRef` to its UTF-8 byte slice.
    pub inline fn resolveKey(self: *const Document, ref: KeyRef) []const u8 {
        const base = if (ref.in_str_buf) self.str_buf else self.backing;
        return base[ref.offset .. ref.offset + ref.len];
    }

    /// Resolve a `.string` node's UTF-8 byte slice.
    pub inline fn resolveString(self: *const Document, node: Node) []const u8 {
        const off: usize = @intCast(node.payload.u);
        const slen = node.stringLen();
        const base = if (node.stringInStrBuf()) self.str_buf else self.backing;
        return base[off .. off + slen];
    }

    /// Count total DOM nodes in the document (root table + all descendants).
    pub fn countNodes(self: *const Document) usize {
        return self.root().countNodes();
    }

    /// Serialize this document back to valid TOML 1.0.0.
    /// Caller owns the returned slice and frees it with `allocator.free()`.
    pub fn stringify(self: *const Document, allocator: Allocator) TomlError![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.stringifyInto(allocator, &out);
        return out.toOwnedSlice(allocator);
    }

    /// Append this document's TOML 1.0.0 representation to `out`.
    pub fn stringifyInto(self: *const Document, allocator: Allocator, out: *std.ArrayList(u8)) TomlError!void {
        const est = @max(@as(usize, 64), self.backing.len + self.backing.len / 2);
        try out.ensureUnusedCapacity(allocator, est);
        var w = Writer.init(self, allocator, out);
        defer w.deinit();
        try w.writeDocument();
        w.flush();
    }
};

/// Lightweight handle to a value inside a `Document`.
pub const Value = struct {
    doc: *const Document,
    idx: u32,

    pub inline fn node(self: Value) Node {
        return self.doc.nodes[self.idx];
    }

    pub inline fn rawTag(self: Value) Tag {
        return self.node().rawTag();
    }

    pub inline fn tag(self: Value) ValueTag {
        return switch (self.rawTag()) {
            .bool_false, .bool_true => .bool,
            .int => .int,
            .float => .float,
            .string => .string,
            .offset_datetime => .offset_datetime,
            .local_datetime => .local_datetime,
            .local_date => .local_date,
            .local_time => .local_time,
            .array, .array_of_tables => .array,
            .table => .table,
        };
    }

    pub inline fn asBool(self: Value) ?bool {
        return switch (self.rawTag()) {
            .bool_false => false,
            .bool_true => true,
            else => null,
        };
    }

    pub inline fn asInt(self: Value) ?i64 {
        const n = self.node();
        return if (n.rawTag() == .int) n.payload.i else null;
    }

    pub inline fn asFloat(self: Value) ?f64 {
        const n = self.node();
        return if (n.rawTag() == .float) n.payload.f else null;
    }

    pub inline fn asString(self: Value) ?[]const u8 {
        const n = self.node();
        return if (n.rawTag() == .string) self.doc.resolveString(n) else null;
    }

    pub inline fn asDateTime(self: Value) ?DateTime {
        const n = self.node();
        return switch (n.rawTag()) {
            .offset_datetime, .local_datetime, .local_date, .local_time => n.unpackDateTime(),
            else => null,
        };
    }

    pub inline fn len(self: Value) usize {
        const n = self.node();
        return switch (n.rawTag()) {
            .array, .array_of_tables => self.doc.arrays[@intCast(n.payload.u)].items.items.len,
            .table => self.doc.tables[@intCast(n.payload.u)].entries.items.len,
            .string => n.stringLen(),
            else => 0,
        };
    }

    /// Look up a key in a table `Value`. Returns `null` if not a table or missing.
    pub fn get(self: Value, key: []const u8) ?Value {
        const n = self.node();
        if (n.rawTag() != .table) return null;
        const tbl = &self.doc.tables[@intCast(n.payload.u)];
        const entries = tbl.entries.items;
        const h = hashKey(key);
        if (tbl.buckets.len == 0) {
            for (entries) |e| {
                if (e.key.len == key.len and e.hash == h) {
                    if (std.mem.eql(u8, self.doc.resolveKey(e.key), key)) {
                        return .{ .doc = self.doc, .idx = e.node_idx };
                    }
                }
            }
            return null;
        }
        const mask = tbl.buckets.len - 1;
        var slot = @as(usize, h) & mask;
        while (true) {
            const b = tbl.buckets[slot];
            if (b == 0) return null;
            const e = entries[b - 1];
            if (e.key.len == key.len and e.hash == h) {
                if (std.mem.eql(u8, self.doc.resolveKey(e.key), key)) {
                    return .{ .doc = self.doc, .idx = e.node_idx };
                }
            }
            slot = (slot + 1) & mask;
        }
    }

    /// Index into an array `Value`. Returns `null` if not an array or out of bounds.
    pub inline fn at(self: Value, index: usize) ?Value {
        const n = self.node();
        if (n.rawTag() != .array and n.rawTag() != .array_of_tables) return null;
        const items = self.doc.arrays[@intCast(n.payload.u)].items.items;
        if (index >= items.len) return null;
        return .{ .doc = self.doc, .idx = items[index] };
    }

    pub const ArrayIterator = struct {
        doc: *const Document,
        items: []const u32,
        pos: usize = 0,

        pub inline fn next(self: *ArrayIterator) ?Value {
            if (self.pos >= self.items.len) return null;
            const idx = self.items[self.pos];
            self.pos += 1;
            return .{ .doc = self.doc, .idx = idx };
        }
    };

    pub const TableEntryView = struct {
        key: []const u8,
        value: Value,
    };

    pub const TableIterator = struct {
        doc: *const Document,
        entries: []const TableEntry,
        pos: usize = 0,

        pub inline fn next(self: *TableIterator) ?TableEntryView {
            if (self.pos >= self.entries.len) return null;
            const e = self.entries[self.pos];
            self.pos += 1;
            return .{
                .key = self.doc.resolveKey(e.key),
                .value = .{ .doc = self.doc, .idx = e.node_idx },
            };
        }
    };

    pub inline fn arrayIterator(self: Value) ArrayIterator {
        const n = self.node();
        if (n.rawTag() != .array and n.rawTag() != .array_of_tables) {
            return .{ .doc = self.doc, .items = &.{} };
        }
        return .{
            .doc = self.doc,
            .items = self.doc.arrays[@intCast(n.payload.u)].items.items,
        };
    }

    pub inline fn tableIterator(self: Value) TableIterator {
        const n = self.node();
        if (n.rawTag() != .table) {
            return .{ .doc = self.doc, .entries = &.{} };
        }
        return .{
            .doc = self.doc,
            .entries = self.doc.tables[@intCast(n.payload.u)].entries.items,
        };
    }

    /// Count all nodes in the subtree rooted at `self` iteratively in O(depth) stack space.
    pub fn countNodes(self: Value) usize {
        // Root counts every node in `self.doc.nodes`!
        if (self.idx == 0) return self.doc.nodes.len;

        const Frame = struct {
            container_id: u32,
            pos: usize,
            is_table: bool,
        };

        var total: usize = 1;
        const root_node = self.doc.nodes[self.idx];
        var stack_buf: [512]Frame = undefined;
        var sp: usize = 0;
        switch (root_node.rawTag()) {
            .array, .array_of_tables => {
                stack_buf[0] = .{ .container_id = @intCast(root_node.payload.u), .pos = 0, .is_table = false };
                sp = 1;
            },
            .table => {
                stack_buf[0] = .{ .container_id = @intCast(root_node.payload.u), .pos = 0, .is_table = true };
                sp = 1;
            },
            else => return 1,
        }

        while (sp > 0) {
            const top = &stack_buf[sp - 1];
            const child_idx: u32 = if (top.is_table) blk: {
                const entries = self.doc.tables[top.container_id].entries.items;
                if (top.pos >= entries.len) {
                    sp -= 1;
                    continue;
                }
                const idx = entries[top.pos].node_idx;
                top.pos += 1;
                break :blk idx;
            } else blk: {
                const items = self.doc.arrays[top.container_id].items.items;
                if (top.pos >= items.len) {
                    sp -= 1;
                    continue;
                }
                const idx = items[top.pos];
                top.pos += 1;
                break :blk idx;
            };

            const child = self.doc.nodes[child_idx];
            switch (child.rawTag()) {
                .array, .array_of_tables => {
                    total += 1;
                    if (sp < stack_buf.len) {
                        stack_buf[sp] = .{ .container_id = @intCast(child.payload.u), .pos = 0, .is_table = false };
                        sp += 1;
                    } else {
                        total += (Value{ .doc = self.doc, .idx = child_idx }).countNodes() - 1;
                    }
                },
                .table => {
                    total += 1;
                    if (sp < stack_buf.len) {
                        stack_buf[sp] = .{ .container_id = @intCast(child.payload.u), .pos = 0, .is_table = true };
                        sp += 1;
                    } else {
                        total += (Value{ .doc = self.doc, .idx = child_idx }).countNodes() - 1;
                    }
                },
                else => total += 1,
            }
        }
        return total;
    }
};

/// Validate a TOML 1.0.0 document with default options.
pub fn validate(allocator: Allocator, input: []const u8) TomlError!void {
    return validateWithOptions(allocator, input, .{});
}

/// Validate a TOML 1.0.0 document with custom options.
pub fn validateWithOptions(allocator: Allocator, input: []const u8, options: ParseOptions) TomlError!void {
    var doc = try Document.parseWithOptions(allocator, input, options);
    doc.deinit();
}

// ============================================================================
// Parser (TOML 1.0.0, iterative containers, SIMD-accelerated)
// ============================================================================

const FrameKind = enum(u1) {
    array,
    inline_table,
};

const ContainerFrame = struct {
    kind: FrameKind,
    /// For `.array`: `array_id` into `arrays`. For `.inline_table`: `table_id` into `tables`.
    container_id: u32,
    /// Node index of this container in `nodes`.
    node_idx: u32,
    /// For `.inline_table`: the resolved target table & key where the pending value will be stored.
    target_table_id: u32 = 0,
    /// Nesting depth of this container (handles inline tables with dotted keys accurately).
    depth: u32 = 0,
    pending_key: KeyRef = .{ .offset = 0, .len = 0, .in_str_buf = false, .is_bare = false },
    pending_hash: u32 = 0,
};

const Parser = struct {
    aa: Allocator,
    backing: []const u8,
    ptr: [*]const u8,
    len: usize,
    pos: usize,
    max_depth: u32,
    str_buf: std.ArrayList(u8),
    nodes: std.ArrayList(Node),
    tables: std.ArrayList(TableData),
    arrays: std.ArrayList(ArrayData),
    frames: std.ArrayList(ContainerFrame),
    seg_overflow: std.ArrayList(KeyRef),

    inline fn checkU32(n: usize) TomlError!u32 {
        if (n > std.math.maxInt(u32)) return TomlError.OutOfMemory;
        return @intCast(n);
    }

    inline fn resolveKey(self: *const Parser, ref: KeyRef) []const u8 {
        const base = if (ref.in_str_buf) self.str_buf.items else self.backing;
        return base[ref.offset .. ref.offset + ref.len];
    }

    inline fn skipInlineWs(self: *Parser) void {
        self.pos = simd.skipInlineWsPadded(self.ptr, self.pos);
    }

    /// Skip whitespace (space, tab, LF, CRLF) and `#` comments.
    /// Strictly rejects bare `\r` (not followed by `\n`) and invalid control/UTF-8 in comments.
    fn skipWsAndComments(self: *Parser) TomlError!void {
        const p = self.ptr;
        var pos = self.pos;
        const n = self.len;
        while (pos < n) {
            const c = p[pos];
            if (c == ' ' or c == '\t') {
                pos = simd.skipInlineWsPadded(p, pos);
                continue;
            }
            if (c == '\n') {
                pos += 1;
                continue;
            }
            if (c == '\r') {
                if (pos + 1 < n and p[pos + 1] == '\n') {
                    pos += 2;
                    continue;
                }
                self.pos = pos;
                return TomlError.UnexpectedToken;
            }
            if (c == '#') {
                pos = simd.skipCommentPadded(p, pos + 1, n) catch |e| {
                    self.pos = pos;
                    return e;
                };
                continue;
            }
            break;
        }
        self.pos = pos;
    }

    /// After a top-level header or key-value pair: optional inline whitespace,
    /// optional `#` comment, then `\n`, `\r\n`, or EOF.
    fn skipToLineEnd(self: *Parser) TomlError!void {
        self.skipInlineWs();
        if (self.pos >= self.len) return;
        const c = self.ptr[self.pos];
        if (c == '#') {
            self.pos = try simd.skipCommentPadded(self.ptr, self.pos + 1, self.len);
            if (self.pos >= self.len) return;
        }
        const nl = self.ptr[self.pos];
        if (nl == '\n') {
            self.pos += 1;
            return;
        }
        if (nl == '\r') {
            if (self.pos + 1 < self.len and self.ptr[self.pos + 1] == '\n') {
                self.pos += 2;
                return;
            }
            return TomlError.UnexpectedToken;
        }
        return TomlError.UnexpectedToken;
    }

    // ------------------------------------------------------------------------
    // String & Key parsing (all 4 TOML 1.0.0 string forms)
    // ------------------------------------------------------------------------

    const ParsedString = struct {
        offset: u32,
        len: u32,
        in_str_buf: bool,
        clean: bool,
    };

    /// Parse a single-line basic string (`"..."`). Caller verified `ptr[pos] == '"'`.
    /// Does NOT accept `"""` — caller dispatches multi-line when appropriate.
    fn parseSingleBasicString(self: *Parser) TomlError!ParsedString {
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 1; // skip opening '"'
        const start = pos;

        // Fast zero-copy scan (SIMD scanner skips allowed `\t` internally).
        var has_non_ascii = false;
        var has_tab = false;
        while (true) {
            const res = simd.findBasicStringSpecialPadded(p, pos);
            has_non_ascii = has_non_ascii or res.has_non_ascii;
            has_tab = has_tab or res.has_tab;
            pos = res.pos;
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            const c = p[pos];
            if (c == '"') {
                const slen = pos - start;
                if (has_non_ascii and !simd.isValidUtf8(self.backing[start..pos])) {
                    self.pos = start;
                    return TomlError.InvalidUtf8;
                }
                self.pos = pos + 1;
                return .{
                    .offset = try checkU32(start),
                    .len = try checkU32(slen),
                    .in_str_buf = false,
                    .clean = !has_tab,
                };
            }
            if (c == '\\') {
                break; // fall through to slow escape-decoding path
            }
            // Control char (0x00..0x08, 0x0A..0x1F, 0x7F): LF/CR/etc.
            self.pos = pos;
            if (c == '\n' or c == '\r') return TomlError.UnterminatedString;
            return TomlError.UnexpectedToken;
        }

        // Slow path: decode escapes into `str_buf`.
        const out_start = self.str_buf.items.len;
        if (pos > start) {
            if (has_non_ascii and !simd.isValidUtf8(self.backing[start..pos])) {
                self.pos = start;
                return TomlError.InvalidUtf8;
            }
            try self.str_buf.appendSlice(self.aa, self.backing[start..pos]);
        }

        while (true) {
            const c = p[pos];
            if (c == '\\') {
                self.pos = pos;
                pos = try self.decodeEscape(pos);
            } else if (c == '"') {
                self.pos = pos + 1;
                const out_len = self.str_buf.items.len - out_start;
                return .{
                    .offset = try checkU32(out_start),
                    .len = try checkU32(out_len),
                    .in_str_buf = true,
                    .clean = false,
                };
            } else if (c == '\t') {
                try self.str_buf.append(self.aa, '\t');
                pos += 1;
            } else if (c == '\n' or c == '\r') {
                self.pos = pos;
                return TomlError.UnterminatedString;
            } else if (simd.is_forbidden_ctrl[c]) {
                self.pos = pos;
                return TomlError.UnexpectedToken;
            } else {
                const seg_start = pos;
                const res = simd.findBasicStringSpecialPadded(p, pos);
                pos = res.pos;
                if (pos >= n) {
                    self.pos = pos;
                    return TomlError.UnterminatedString;
                }
                if (pos > seg_start) {
                    if (res.has_non_ascii and !simd.isValidUtf8(self.backing[seg_start..pos])) {
                        self.pos = seg_start;
                        return TomlError.InvalidUtf8;
                    }
                    try self.str_buf.appendSlice(self.aa, self.backing[seg_start..pos]);
                }
            }
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
        }
    }

    /// Decode a TOML 1.0.0 escape sequence starting at `pos` (`ptr[pos] == '\\'`).
    /// Appends decoded UTF-8 byte(s) to `str_buf` and returns new `pos`.
    fn decodeEscape(self: *Parser, bs_pos: usize) TomlError!usize {
        const p = self.ptr;
        const n = self.len;
        const esc_pos = bs_pos + 1;
        if (esc_pos >= n) {
            self.pos = esc_pos;
            return TomlError.UnterminatedString;
        }
        const ec = p[esc_pos];
        const decoded = simd.esc_decode[ec];
        if (decoded != 0xFF) {
            try self.str_buf.append(self.aa, decoded);
            return esc_pos + 1;
        }
        if (ec == 'u') {
            if (esc_pos + 5 > n) {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            }
            const cp = simd.parseHex4(p[esc_pos + 1 ..][0..4]) orelse {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            };
            // Reject UTF-16 surrogates (not valid Unicode scalar values).
            if (cp >= 0xD800 and cp <= 0xDFFF) {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            }
            var enc: [4]u8 = undefined;
            const elen = std.unicode.utf8Encode(cp, &enc) catch {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            };
            try self.str_buf.appendSlice(self.aa, enc[0..elen]);
            return esc_pos + 5;
        }
        if (ec == 'U') {
            if (esc_pos + 9 > n) {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            }
            const cp = simd.parseHex8Scalar(p[esc_pos + 1 ..][0..8]) orelse {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            };
            var enc: [4]u8 = undefined;
            const elen = std.unicode.utf8Encode(cp, &enc) catch {
                self.pos = bs_pos;
                return TomlError.InvalidEscape;
            };
            try self.str_buf.appendSlice(self.aa, enc[0..elen]);
            return esc_pos + 9;
        }
        self.pos = bs_pos;
        return TomlError.InvalidEscape;
    }

    /// Parse a single-line literal string (`'...'`). Caller verified `ptr[pos] == '\''`.
    fn parseSingleLiteralString(self: *Parser) TomlError!ParsedString {
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 1; // skip opening '\''
        const start = pos;
        var has_non_ascii = false;
        while (true) {
            const res = simd.findLiteralStringSpecialPadded(p, pos);
            has_non_ascii = has_non_ascii or res.has_non_ascii;
            pos = res.pos;
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            const c = p[pos];
            if (c == '\'') {
                if (has_non_ascii and !simd.isValidUtf8(self.backing[start..pos])) {
                    self.pos = start;
                    return TomlError.InvalidUtf8;
                }
                self.pos = pos + 1;
                return .{
                    .offset = try checkU32(start),
                    .len = try checkU32(pos - start),
                    .in_str_buf = false,
                    .clean = false, // may contain `"` or `\` or `\t`
                };
            }
            self.pos = pos;
            if (c == '\n' or c == '\r') return TomlError.UnterminatedString;
            return TomlError.UnexpectedToken;
        }
    }

    /// Parse a multi-line basic string (`"""..."""`). Caller verified `"""` at `self.pos`.
    fn parseMultilineBasicString(self: *Parser) TomlError!ParsedString {
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 3; // skip opening `"""`

        // Trim a single newline immediately following the opening delimiter.
        if (pos < n) {
            if (p[pos] == '\n') {
                pos += 1;
            } else if (p[pos] == '\r' and pos + 1 < n and p[pos + 1] == '\n') {
                pos += 2;
            }
        }

        const start = pos;
        var has_non_ascii = false;

        // Zero-copy fast path (handles 99%+ of real-world multi-line strings!).
        while (true) {
            const res = simd.findMlBasicSpecialPadded(p, pos);
            has_non_ascii = has_non_ascii or res.has_non_ascii;
            pos = res.pos;
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            const c = p[pos];
            if (c == '"') {
                var q: usize = 1;
                while (pos + q < n and p[pos + q] == '"') q += 1;
                if (q < 3) {
                    pos += q;
                    continue;
                }
                if (q > 5) {
                    self.pos = pos;
                    return TomlError.UnexpectedToken;
                }
                const extra = q - 3; // 0, 1, or 2 trailing quotes belong to content
                const end = pos + extra;
                if (has_non_ascii and !simd.isValidUtf8(self.backing[start..end])) {
                    self.pos = start;
                    return TomlError.InvalidUtf8;
                }
                self.pos = pos + q;
                return .{
                    .offset = try checkU32(start),
                    .len = try checkU32(end - start),
                    .in_str_buf = false,
                    .clean = false,
                };
            }
            if (c == '\r') {
                if (pos + 1 < n and p[pos + 1] == '\n') {
                    pos += 2;
                    continue;
                }
                self.pos = pos;
                return TomlError.UnexpectedToken;
            }
            if (c == '\\') {
                break; // fall through to slow path for escape / line-ending trim
            }
            // Forbidden control char.
            self.pos = pos;
            return TomlError.UnexpectedToken;
        }

        // Slow path: copy prefix and process escapes + line-ending backslash trims.
        const out_start = self.str_buf.items.len;
        if (pos > start) {
            if (has_non_ascii and !simd.isValidUtf8(self.backing[start..pos])) {
                self.pos = start;
                return TomlError.InvalidUtf8;
            }
            try self.str_buf.appendSlice(self.aa, self.backing[start..pos]);
        }

        while (true) {
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            const c = p[pos];
            if (c == '"') {
                var q: usize = 1;
                while (pos + q < n and p[pos + q] == '"') q += 1;
                if (q < 3) {
                    try self.str_buf.appendNTimes(self.aa, '"', q);
                    pos += q;
                    continue;
                }
                if (q > 5) {
                    self.pos = pos;
                    return TomlError.UnexpectedToken;
                }
                const extra = q - 3;
                if (extra > 0) try self.str_buf.appendNTimes(self.aa, '"', extra);
                self.pos = pos + q;
                return .{
                    .offset = try checkU32(out_start),
                    .len = try checkU32(self.str_buf.items.len - out_start),
                    .in_str_buf = true,
                    .clean = false,
                };
            }
            if (c == '\r') {
                if (pos + 1 < n and p[pos + 1] == '\n') {
                    try self.str_buf.appendSlice(self.aa, "\r\n");
                    pos += 2;
                    continue;
                }
                self.pos = pos;
                return TomlError.UnexpectedToken;
            }
            if (c == '\\') {
                // Check for line-ending backslash: `\` + [ \t]* + (\n | \r\n)
                var ws = pos + 1;
                while (ws < n and (p[ws] == ' ' or p[ws] == '\t')) ws += 1;
                if (ws < n and (p[ws] == '\n' or (p[ws] == '\r' and ws + 1 < n and p[ws + 1] == '\n'))) {
                    // Line-ending backslash: trim newline and ALL following ws/newlines!
                    pos = ws;
                    while (pos < n) {
                        const wc = p[pos];
                        if (wc == ' ' or wc == '\t' or wc == '\n') {
                            pos += 1;
                        } else if (wc == '\r') {
                            if (pos + 1 < n and p[pos + 1] == '\n') {
                                pos += 2;
                            } else {
                                self.pos = pos;
                                return TomlError.UnexpectedToken;
                            }
                        } else {
                            break;
                        }
                    }
                    continue;
                }
                // Otherwise, if there were spaces after `\` without a newline, it's invalid!
                if (ws > pos + 1) {
                    self.pos = pos;
                    return TomlError.InvalidEscape;
                }
                self.pos = pos;
                pos = try self.decodeEscape(pos);
                continue;
            }
            if (simd.is_forbidden_ml_ctrl[c]) {
                self.pos = pos;
                return TomlError.UnexpectedToken;
            }

            const seg_start = pos;
            const res = simd.findMlBasicSpecialPadded(p, pos);
            pos = res.pos;
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            if (pos > seg_start) {
                if (res.has_non_ascii and !simd.isValidUtf8(self.backing[seg_start..pos])) {
                    self.pos = seg_start;
                    return TomlError.InvalidUtf8;
                }
                try self.str_buf.appendSlice(self.aa, self.backing[seg_start..pos]);
            }
        }
    }

    /// Parse a multi-line literal string (`'''...'''`). Caller verified `'''` at `self.pos`.
    /// Always 100% zero-copy!
    fn parseMultilineLiteralString(self: *Parser) TomlError!ParsedString {
        const p = self.ptr;
        const n = self.len;
        var pos = self.pos + 3; // skip opening `'''`

        if (pos < n) {
            if (p[pos] == '\n') {
                pos += 1;
            } else if (p[pos] == '\r' and pos + 1 < n and p[pos + 1] == '\n') {
                pos += 2;
            }
        }

        const start = pos;
        var has_non_ascii = false;
        while (true) {
            const res = simd.findMlLiteralSpecialPadded(p, pos);
            has_non_ascii = has_non_ascii or res.has_non_ascii;
            pos = res.pos;
            if (pos >= n) {
                self.pos = pos;
                return TomlError.UnterminatedString;
            }
            const c = p[pos];
            if (c == '\'') {
                var q: usize = 1;
                while (pos + q < n and p[pos + q] == '\'') q += 1;
                if (q < 3) {
                    pos += q;
                    continue;
                }
                if (q > 5) {
                    self.pos = pos;
                    return TomlError.UnexpectedToken;
                }
                const extra = q - 3;
                const end = pos + extra;
                if (has_non_ascii and !simd.isValidUtf8(self.backing[start..end])) {
                    self.pos = start;
                    return TomlError.InvalidUtf8;
                }
                self.pos = pos + q;
                return .{
                    .offset = try checkU32(start),
                    .len = try checkU32(end - start),
                    .in_str_buf = false,
                    .clean = false,
                };
            }
            if (c == '\r') {
                if (pos + 1 < n and p[pos + 1] == '\n') {
                    pos += 2;
                    continue;
                }
                self.pos = pos;
                return TomlError.UnexpectedToken;
            }
            self.pos = pos;
            return TomlError.UnexpectedToken;
        }
    }

    /// Parse a single key segment (bare, basic `"..."`, or literal `'...'`).
    /// Multi-line strings (`"""`/`'''`) are forbidden as keys in TOML 1.0.0.
    fn parseKeySegment(self: *Parser) TomlError!KeyRef {
        self.skipInlineWs();
        if (self.pos >= self.len) return TomlError.UnexpectedEnd;
        const p = self.ptr;
        const c = p[self.pos];
        if (c == '"') {
            if (self.pos + 2 < self.len and p[self.pos + 1] == '"' and p[self.pos + 2] == '"') {
                return TomlError.UnexpectedToken;
            }
            const ps = try self.parseSingleBasicString();
            const key_bytes = if (ps.in_str_buf)
                self.str_buf.items[ps.offset .. ps.offset + ps.len]
            else
                self.backing[ps.offset .. ps.offset + ps.len];
            return .{
                .offset = ps.offset,
                .len = ps.len,
                .in_str_buf = ps.in_str_buf,
                .is_bare = simd.isBareKeyOnly(key_bytes),
            };
        }
        if (c == '\'') {
            if (self.pos + 2 < self.len and p[self.pos + 1] == '\'' and p[self.pos + 2] == '\'') {
                return TomlError.UnexpectedToken;
            }
            const ps = try self.parseSingleLiteralString();
            const key_bytes = self.backing[ps.offset .. ps.offset + ps.len];
            return .{
                .offset = ps.offset,
                .len = ps.len,
                .in_str_buf = false,
                .is_bare = simd.isBareKeyOnly(key_bytes),
            };
        }
        const start = self.pos;
        const end = simd.scanBareKeyPadded(p, start);
        if (end == start) return TomlError.UnexpectedToken;
        self.pos = end;
        return .{
            .offset = @intCast(start),
            .len = @intCast(end - start),
            .in_str_buf = false,
            .is_bare = true,
        };
    }

    /// Parse a dotted key path (`a.b."c".'d'`) into either `stack_buf` (zero-alloc
    /// fast path for <= 16 segments) or `self.seg_overflow`.
    fn parseDottedKeyPath(self: *Parser, stack_buf: *[16]KeyRef) TomlError![]const KeyRef {
        var count: usize = 0;
        var using_overflow = false;
        while (true) {
            const seg = try self.parseKeySegment();
            if (!using_overflow) {
                if (count < stack_buf.len) {
                    stack_buf[count] = seg;
                    count += 1;
                } else {
                    self.seg_overflow.clearRetainingCapacity();
                    try self.seg_overflow.appendSlice(self.aa, stack_buf[0..count]);
                    try self.seg_overflow.append(self.aa, seg);
                    using_overflow = true;
                }
            } else {
                try self.seg_overflow.append(self.aa, seg);
            }
            self.skipInlineWs();
            if (self.pos < self.len and self.ptr[self.pos] == '.') {
                self.pos += 1;
                continue;
            }
            break;
        }
        return if (using_overflow) self.seg_overflow.items else stack_buf[0..count];
    }

    // ------------------------------------------------------------------------
    // Table lookup, insertion, and TOML 1.0.0 state-machine navigation
    // ------------------------------------------------------------------------

    fn findInTable(self: *const Parser, table_id: u32, key_bytes: []const u8, h: u32) ?u32 {
        const tbl = &self.tables.items[table_id];
        const entries = tbl.entries.items;
        if (tbl.buckets.len == 0) {
            for (entries) |e| {
                if (e.key.len == key_bytes.len and e.hash == h) {
                    if (std.mem.eql(u8, self.resolveKey(e.key), key_bytes)) {
                        return e.node_idx;
                    }
                }
            }
            return null;
        }
        const mask = tbl.buckets.len - 1;
        var slot = @as(usize, h) & mask;
        while (true) {
            const b = tbl.buckets[slot];
            if (b == 0) return null;
            const e = entries[b - 1];
            if (e.key.len == key_bytes.len and e.hash == h) {
                if (std.mem.eql(u8, self.resolveKey(e.key), key_bytes)) {
                    return e.node_idx;
                }
            }
            slot = (slot + 1) & mask;
        }
    }

    fn rebuildBuckets(self: *Parser, table_id: u32, new_cap: usize) TomlError!void {
        const buckets = try self.aa.alloc(u32, new_cap);
        @memset(buckets, 0);
        const mask = new_cap - 1;
        const entries = self.tables.items[table_id].entries.items;
        for (entries, 0..) |e, idx| {
            var slot = @as(usize, e.hash) & mask;
            while (buckets[slot] != 0) slot = (slot + 1) & mask;
            buckets[slot] = @intCast(idx + 1);
        }
        self.tables.items[table_id].buckets = buckets;
    }

    /// Insert a new `(key_ref, node_idx)` into `table_id`. Caller guarantees key does not exist.
    fn insertIntoTable(self: *Parser, table_id: u32, key_ref: KeyRef, h: u32, node_idx: u32) TomlError!void {
        const tbl = &self.tables.items[table_id];
        const tag = self.nodes.items[node_idx].rawTag();
        if (tag == .table or tag == .array_of_tables or tag == .array) {
            tbl.has_nested = true;
        }
        const new_idx: u32 = try checkU32(tbl.entries.items.len);
        try tbl.entries.append(self.aa, .{
            .key = key_ref,
            .hash = h,
            .node_idx = node_idx,
        });

        const len_after = tbl.entries.items.len;
        const b_len = tbl.buckets.len;
        if (b_len == 0) {
            if (len_after > HASH_THRESHOLD) {
                try self.rebuildBuckets(table_id, 64);
            }
            return;
        }
        if (len_after * 2 >= b_len) {
            try self.rebuildBuckets(table_id, b_len * 2);
            return;
        }
        const mask = b_len - 1;
        var slot = @as(usize, h) & mask;
        const buckets = tbl.buckets;
        while (buckets[slot] != 0) slot = (slot + 1) & mask;
        buckets[slot] = new_idx + 1;
    }

    fn createChildTable(self: *Parser, parent_id: u32, state: TableState, owner_scope: u32) TomlError!struct { table_id: u32, node_idx: u32 } {
        const parent_depth = self.tables.items[parent_id].depth;
        if (parent_depth >= self.max_depth) return TomlError.DepthExceeded;
        const tid: u32 = try checkU32(self.tables.items.len);
        try self.tables.append(self.aa, .{
            .state = state,
            .owner_scope = owner_scope,
            .depth = parent_depth + 1,
        });
        const nid: u32 = try checkU32(self.nodes.items.len);
        try self.nodes.append(self.aa, Node.makeTable(tid));
        return .{ .table_id = tid, .node_idx = nid };
    }

    /// Navigate intermediate segments `[0..segs.len - 1]` of a `[table]` or `[[aot]]` header.
    fn navigateHeaderIntermediate(self: *Parser, segs: []const KeyRef) TomlError!u32 {
        var cur_id: u32 = 0; // root
        for (segs) |seg| {
            const key_bytes = self.resolveKey(seg);
            const h = hashKey(key_bytes);
            if (self.findInTable(cur_id, key_bytes, h)) |existing_nid| {
                const n = self.nodes.items[existing_nid];
                switch (n.rawTag()) {
                    .table => {
                        const tid: u32 = @intCast(n.payload.u);
                        if (self.tables.items[tid].state == .sealed) {
                            return TomlError.DuplicateKey;
                        }
                        cur_id = tid;
                    },
                    .array_of_tables => {
                        const aid: u32 = @intCast(n.payload.u);
                        const items = self.arrays.items[aid].items.items;
                        if (items.len == 0) return TomlError.DuplicateKey;
                        const last_node = self.nodes.items[items[items.len - 1]];
                        if (last_node.rawTag() != .table) return TomlError.DuplicateKey;
                        cur_id = @intCast(last_node.payload.u);
                    },
                    else => return TomlError.DuplicateKey,
                }
            } else {
                const created = try self.createChildTable(cur_id, .implicit_super, 0);
                try self.insertIntoTable(cur_id, seg, h, created.node_idx);
                cur_id = created.table_id;
            }
        }
        return cur_id;
    }

    /// Open a standard `[a.b.c]` table header.
    fn openStandardTable(self: *Parser, segs: []const KeyRef) TomlError!u32 {
        const parent_id = try self.navigateHeaderIntermediate(segs[0 .. segs.len - 1]);
        const last = segs[segs.len - 1];
        const key_bytes = self.resolveKey(last);
        const h = hashKey(key_bytes);
        if (self.findInTable(parent_id, key_bytes, h)) |existing_nid| {
            const n = self.nodes.items[existing_nid];
            if (n.rawTag() != .table) return TomlError.DuplicateKey;
            const tid: u32 = @intCast(n.payload.u);
            if (self.tables.items[tid].state != .implicit_super) {
                return TomlError.DuplicateKey;
            }
            self.tables.items[tid].state = .explicit_header;
            return tid;
        }
        const created = try self.createChildTable(parent_id, .explicit_header, 0);
        try self.insertIntoTable(parent_id, last, h, created.node_idx);
        return created.table_id;
    }

    /// Open an `[[a.b.c]]` array-of-tables entry.
    fn openArrayOfTables(self: *Parser, segs: []const KeyRef) TomlError!u32 {
        const parent_id = try self.navigateHeaderIntermediate(segs[0 .. segs.len - 1]);
        const last = segs[segs.len - 1];
        const key_bytes = self.resolveKey(last);
        const h = hashKey(key_bytes);
        var aid: u32 = undefined;
        if (self.findInTable(parent_id, key_bytes, h)) |existing_nid| {
            const n = self.nodes.items[existing_nid];
            if (n.rawTag() != .array_of_tables) return TomlError.DuplicateKey;
            aid = @intCast(n.payload.u);
        } else {
            aid = try checkU32(self.arrays.items.len);
            try self.arrays.append(self.aa, .{});
            const arr_nid: u32 = try checkU32(self.nodes.items.len);
            try self.nodes.append(self.aa, Node.makeArray(aid, true));
            try self.insertIntoTable(parent_id, last, h, arr_nid);
        }
        const elem = try self.createChildTable(parent_id, .explicit_header, 0);
        try self.arrays.items[aid].items.append(self.aa, elem.node_idx);
        return elem.table_id;
    }

    /// Resolve a dotted key path inside `scope_table_id` (either a `[header]` table
    /// or an open inline `{...}` table) and return the final parent table, leaf key, and hash.
    fn resolveDottedTarget(self: *Parser, scope_table_id: u32, segs: []const KeyRef) TomlError!struct { table_id: u32, leaf: KeyRef, hash: u32 } {
        var cur_id = scope_table_id;
        for (segs[0 .. segs.len - 1]) |seg| {
            const key_bytes = self.resolveKey(seg);
            const h = hashKey(key_bytes);
            if (self.findInTable(cur_id, key_bytes, h)) |existing_nid| {
                const n = self.nodes.items[existing_nid];
                if (n.rawTag() != .table) return TomlError.DuplicateKey;
                const tid: u32 = @intCast(n.payload.u);
                const st = self.tables.items[tid].state;
                switch (st) {
                    .dotted_defined => {
                        if (self.tables.items[tid].owner_scope != scope_table_id) {
                            return TomlError.DuplicateKey;
                        }
                        cur_id = tid;
                    },
                    .implicit_super => {
                        // A super-table created implicitly by `[a.b.c]` may be extended
                        // by dotted keys in `[a]` (e.g. `b.x = 1`), after which `[a.b]`
                        // can no longer be explicitly defined.
                        self.tables.items[tid].state = .dotted_defined;
                        self.tables.items[tid].owner_scope = scope_table_id;
                        cur_id = tid;
                    },
                    .explicit_header, .sealed, .root => return TomlError.DuplicateKey,
                }
            } else {
                const created = try self.createChildTable(cur_id, .dotted_defined, scope_table_id);
                try self.insertIntoTable(cur_id, seg, h, created.node_idx);
                cur_id = created.table_id;
            }
        }
        const leaf = segs[segs.len - 1];
        const leaf_bytes = self.resolveKey(leaf);
        const leaf_hash = hashKey(leaf_bytes);
        if (self.findInTable(cur_id, leaf_bytes, leaf_hash) != null) {
            return TomlError.DuplicateKey;
        }
        return .{ .table_id = cur_id, .leaf = leaf, .hash = leaf_hash };
    }

    // ------------------------------------------------------------------------
    // Scalar value parsing
    // ------------------------------------------------------------------------

    fn parseScalarNode(self: *Parser) TomlError!u32 {
        if (self.pos >= self.len) return TomlError.UnexpectedEnd;
        const p = self.ptr;
        const c = p[self.pos];

        if (c == '"') {
            const ps = if (self.pos + 2 < self.len and p[self.pos + 1] == '"' and p[self.pos + 2] == '"')
                try self.parseMultilineBasicString()
            else
                try self.parseSingleBasicString();
            const nid: u32 = try checkU32(self.nodes.items.len);
            try self.nodes.append(self.aa, Node.makeString(ps.offset, ps.len, ps.in_str_buf, ps.clean));
            return nid;
        }

        if (c == '\'') {
            const ps = if (self.pos + 2 < self.len and p[self.pos + 1] == '\'' and p[self.pos + 2] == '\'')
                try self.parseMultilineLiteralString()
            else
                try self.parseSingleLiteralString();
            const nid: u32 = try checkU32(self.nodes.items.len);
            try self.nodes.append(self.aa, Node.makeString(ps.offset, ps.len, ps.in_str_buf, ps.clean));
            return nid;
        }

        // Unquoted scalar: bool, datetime (including space-separated), int, or float.
        const start = self.pos;
        var end = start;
        while (end < self.len and !simd.is_val_delim[p[end]]) end += 1;
        if (end == start) return TomlError.UnexpectedToken;

        // Check for space-separated TOML 1.0.0 datetime: `YYYY-MM-DD HH:MM:SS...`
        // Note: ONLY ASCII space 0x20 is allowed as separator, never tab.
        const tok_len = end - start;
        if (tok_len == 10 and p[start + 4] == '-' and p[start + 7] == '-' and end < self.len and p[end] == ' ') {
            if (end + 1 < self.len and p[end + 1] >= '0' and p[end + 1] <= '9') {
                var tend = end + 1;
                while (tend < self.len and !simd.is_val_delim[p[tend]]) tend += 1;
                end = tend;
            }
        }

        self.pos = end;
        const raw = self.backing[start..end];
        const nid: u32 = try checkU32(self.nodes.items.len);

        // Booleans.
        if (raw.len == 4 and std.mem.eql(u8, raw, "true")) {
            try self.nodes.append(self.aa, Node.makeBool(true));
            return nid;
        }
        if (raw.len == 5 and std.mem.eql(u8, raw, "false")) {
            try self.nodes.append(self.aa, Node.makeBool(false));
            return nid;
        }

        // Date / DateTime / Time dispatch:
        // - `YYYY-MM-DD...`: 4 leading digits followed by `-` (cannot match any valid TOML number,
        //   since `-` inside a float only ever follows `e`/`E`, never 4 digits).
        // - `HH:MM:SS...`: 2 leading digits followed by `:` (`:` never appears in any number).
        const is_date_shape = raw.len >= 5 and raw[4] == '-' and
            (raw[0] >= '0' and raw[0] <= '9') and
            (raw[1] >= '0' and raw[1] <= '9') and
            (raw[2] >= '0' and raw[2] <= '9') and
            (raw[3] >= '0' and raw[3] <= '9');
        const is_time_shape = raw.len >= 3 and raw[2] == ':' and
            (raw[0] >= '0' and raw[0] <= '9') and
            (raw[1] >= '0' and raw[1] <= '9');
        if (is_date_shape or is_time_shape) {
            const dt = datetime.parseSlice(raw) catch {
                self.pos = start;
                return TomlError.InvalidDateTime;
            };
            try self.nodes.append(self.aa, Node.makeDateTime(dt));
            return nid;
        }

        // Numbers (decimal int, hex/oct/bin int, float, inf/nan).
        const parsed = number_parse.parseSlice(raw) catch {
            self.pos = start;
            return TomlError.InvalidNumber;
        };
        switch (parsed) {
            .int => |iv| try self.nodes.append(self.aa, Node.makeInt(iv)),
            .float => |fv| try self.nodes.append(self.aa, Node.makeFloat(fv)),
        }
        return nid;
    }

    // ------------------------------------------------------------------------
    // Iterative Value Parser (handles arbitrary nesting of `[...]` & `{...}`)
    // ------------------------------------------------------------------------

    fn parseValue(self: *Parser, base_depth: u32) TomlError!u32 {
        self.frames.clearRetainingCapacity();

        const State = enum {
            parse_val,
            attach_val,
            array_next,
            inline_next,
        };

        var pending_node: u32 = 0;

        state_loop: switch (State.parse_val) {
            .parse_val => {
                if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                const c = self.ptr[self.pos];
                if (c == '[') {
                    const cur_depth: u32 = if (self.frames.items.len > 0) blk: {
                        const top = self.frames.items[self.frames.items.len - 1];
                        break :blk if (top.kind == .inline_table)
                            self.tables.items[top.target_table_id].depth
                        else
                            top.depth;
                    } else base_depth;
                    if (cur_depth >= self.max_depth) {
                        return TomlError.DepthExceeded;
                    }
                    const next_depth = cur_depth + 1;
                    self.pos += 1;
                    const aid: u32 = try checkU32(self.arrays.items.len);
                    try self.arrays.append(self.aa, .{});
                    const nid: u32 = try checkU32(self.nodes.items.len);
                    try self.nodes.append(self.aa, Node.makeArray(aid, false));

                    try self.skipWsAndComments();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    if (self.ptr[self.pos] == ']') {
                        self.pos += 1;
                        pending_node = nid;
                        continue :state_loop .attach_val;
                    }

                    try self.frames.append(self.aa, .{
                        .kind = .array,
                        .container_id = aid,
                        .node_idx = nid,
                        .depth = next_depth,
                    });
                    continue :state_loop .parse_val;
                }

                if (c == '{') {
                    const cur_depth: u32 = if (self.frames.items.len > 0) blk: {
                        const top = self.frames.items[self.frames.items.len - 1];
                        break :blk if (top.kind == .inline_table)
                            self.tables.items[top.target_table_id].depth
                        else
                            top.depth;
                    } else base_depth;
                    if (cur_depth >= self.max_depth) {
                        return TomlError.DepthExceeded;
                    }
                    const next_depth = cur_depth + 1;
                    self.pos += 1;
                    const tid: u32 = try checkU32(self.tables.items.len);
                    try self.tables.append(self.aa, .{
                        .state = .explicit_header, // active while open; sealed on `}`
                        .owner_scope = tid,
                        .depth = next_depth,
                    });
                    const nid: u32 = try checkU32(self.nodes.items.len);
                    try self.nodes.append(self.aa, Node.makeTable(tid));

                    self.skipInlineWs();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    if (self.ptr[self.pos] == '}') {
                        self.pos += 1;
                        self.tables.items[tid].state = .sealed;
                        pending_node = nid;
                        continue :state_loop .attach_val;
                    }

                    // Parse first `key = val` inside inline table.
                    const key_pos = self.pos;
                    var seg_buf: [16]KeyRef = undefined;
                    const segs = try self.parseDottedKeyPath(&seg_buf);
                    self.skipInlineWs();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    if (self.ptr[self.pos] != '=') return TomlError.UnexpectedToken;
                    self.pos += 1;
                    const target = self.resolveDottedTarget(tid, segs) catch |err| {
                        self.pos = key_pos;
                        return err;
                    };
                    self.skipInlineWs();

                    try self.frames.append(self.aa, .{
                        .kind = .inline_table,
                        .container_id = tid,
                        .node_idx = nid,
                        .target_table_id = target.table_id,
                        .depth = next_depth,
                        .pending_key = target.leaf,
                        .pending_hash = target.hash,
                    });
                    continue :state_loop .parse_val;
                }

                // Scalar value: fast-attach directly when inside an array!
                pending_node = try self.parseScalarNode();
                if (self.frames.items.len > 0) {
                    const top = &self.frames.items[self.frames.items.len - 1];
                    if (top.kind == .array) {
                        try self.arrays.items[top.container_id].items.append(self.aa, pending_node);
                        continue :state_loop .array_next;
                    }
                }
                continue :state_loop .attach_val;
            },

            .attach_val => {
                if (self.frames.items.len == 0) {
                    return pending_node;
                }
                const top = &self.frames.items[self.frames.items.len - 1];
                switch (top.kind) {
                    .array => {
                        try self.arrays.items[top.container_id].items.append(self.aa, pending_node);
                        continue :state_loop .array_next;
                    },
                    .inline_table => {
                        try self.insertIntoTable(top.target_table_id, top.pending_key, top.pending_hash, pending_node);
                        continue :state_loop .inline_next;
                    },
                }
            },

            .array_next => {
                try self.skipWsAndComments();
                if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                const c = self.ptr[self.pos];
                if (c == ',') {
                    self.pos += 1;
                    try self.skipWsAndComments();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    if (self.ptr[self.pos] == ']') {
                        self.pos += 1;
                        const finished = self.frames.pop().?;
                        pending_node = finished.node_idx;
                        continue :state_loop .attach_val;
                    }
                    continue :state_loop .parse_val;
                }
                if (c == ']') {
                    self.pos += 1;
                    const finished = self.frames.pop().?;
                    pending_node = finished.node_idx;
                    continue :state_loop .attach_val;
                }
                return TomlError.UnexpectedToken;
            },

            .inline_next => {
                self.skipInlineWs();
                if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                const c = self.ptr[self.pos];
                if (c == ',') {
                    self.pos += 1;
                    self.skipInlineWs();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    // Trailing comma is FORBIDDEN in TOML 1.0.0 inline tables!
                    if (self.ptr[self.pos] == '}') return TomlError.UnexpectedToken;

                    const top = &self.frames.items[self.frames.items.len - 1];
                    const key_pos = self.pos;
                    var seg_buf: [16]KeyRef = undefined;
                    const segs = try self.parseDottedKeyPath(&seg_buf);
                    self.skipInlineWs();
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    if (self.ptr[self.pos] != '=') return TomlError.UnexpectedToken;
                    self.pos += 1;
                    const target = self.resolveDottedTarget(top.container_id, segs) catch |err| {
                        self.pos = key_pos;
                        return err;
                    };
                    self.skipInlineWs();

                    top.target_table_id = target.table_id;
                    top.pending_key = target.leaf;
                    top.pending_hash = target.hash;
                    continue :state_loop .parse_val;
                }
                if (c == '}') {
                    self.pos += 1;
                    const finished = self.frames.pop().?;
                    // Seal the inline table so nothing outside can mutate it.
                    self.tables.items[finished.container_id].state = .sealed;
                    pending_node = finished.node_idx;
                    continue :state_loop .attach_val;
                }
                return TomlError.UnexpectedToken;
            },
        }
    }

    // ------------------------------------------------------------------------
    // Top-level document loop
    // ------------------------------------------------------------------------

    fn parseDocument(self: *Parser) TomlError!void {
        var current_table_id: u32 = 0; // root
        var seg_buf: [16]KeyRef = undefined;

        while (true) {
            try self.skipWsAndComments();
            if (self.pos >= self.len) break;

            if (self.ptr[self.pos] == '[') {
                const header_pos = self.pos;
                if (self.pos + 1 < self.len and self.ptr[self.pos + 1] == '[') {
                    // Array of tables: `[[a.b.c]]`
                    self.pos += 2;
                    const segs = try self.parseDottedKeyPath(&seg_buf);
                    self.skipInlineWs();
                    if (self.pos + 1 >= self.len or self.ptr[self.pos] != ']' or self.ptr[self.pos + 1] != ']') {
                        return TomlError.UnexpectedToken;
                    }
                    self.pos += 2;
                    try self.skipToLineEnd();
                    current_table_id = self.openArrayOfTables(segs) catch |err| {
                        self.pos = header_pos;
                        return err;
                    };
                } else {
                    // Standard table: `[a.b.c]`
                    self.pos += 1;
                    const segs = try self.parseDottedKeyPath(&seg_buf);
                    self.skipInlineWs();
                    if (self.pos >= self.len or self.ptr[self.pos] != ']') {
                        return TomlError.UnexpectedToken;
                    }
                    self.pos += 1;
                    try self.skipToLineEnd();
                    current_table_id = self.openStandardTable(segs) catch |err| {
                        self.pos = header_pos;
                        return err;
                    };
                }
                continue;
            }

            // Fast path for the 95% case: single bare key `name = value`
            const p = self.ptr;
            const first_c = p[self.pos];
            if (simd.is_bare_key[first_c]) {
                const kstart = self.pos;
                const kend = simd.scanBareKeyPadded(p, kstart);
                const after_ws = simd.skipInlineWsPadded(p, kend);
                if (after_ws < self.len and p[after_ws] == '=') {
                    const key_bytes = self.backing[kstart..kend];
                    const kh = hashKey(key_bytes);
                    if (self.findInTable(current_table_id, key_bytes, kh) != null) {
                        return TomlError.DuplicateKey;
                    }
                    self.pos = simd.skipInlineWsPadded(p, after_ws + 1);
                    if (self.pos >= self.len) return TomlError.UnexpectedEnd;
                    const vc = p[self.pos];
                    const val_nid = if (vc != '[' and vc != '{')
                        try self.parseScalarNode()
                    else
                        try self.parseValue(self.tables.items[current_table_id].depth);
                    try self.insertIntoTable(current_table_id, .{
                        .offset = @intCast(kstart),
                        .len = @intCast(kend - kstart),
                        .in_str_buf = false,
                        .is_bare = true,
                    }, kh, val_nid);
                    try self.skipToLineEnd();
                    continue;
                }
            }

            // General key-value pair: quoted or dotted `k1.k2 = value`
            const key_pos = self.pos;
            const segs = try self.parseDottedKeyPath(&seg_buf);
            self.skipInlineWs();
            if (self.pos >= self.len) return TomlError.UnexpectedEnd;
            if (self.ptr[self.pos] != '=') return TomlError.UnexpectedToken;
            self.pos += 1;
            const target = self.resolveDottedTarget(current_table_id, segs) catch |err| {
                self.pos = key_pos;
                return err;
            };
            self.skipInlineWs();
            if (self.pos >= self.len) return TomlError.UnexpectedEnd;
            const vc = self.ptr[self.pos];
            const val_nid = if (vc != '[' and vc != '{')
                try self.parseScalarNode()
            else
                try self.parseValue(self.tables.items[target.table_id].depth);
            try self.insertIntoTable(target.table_id, target.leaf, target.hash, val_nid);
            try self.skipToLineEnd();
        }
    }
};

// ============================================================================
// Document Serializer (zero-alloc direct buffer, TOML 1.0.0 compliant)
// ============================================================================

const Writer = struct {
    doc: *const Document,
    allocator: Allocator,
    out: *std.ArrayList(u8),
    dst: [*]u8,
    end: [*]u8,
    inline_stack: std.ArrayList(InlineFrame),

    fn init(doc: *const Document, allocator: Allocator, out: *std.ArrayList(u8)) Writer {
        const base = out.items.ptr;
        return .{
            .doc = doc,
            .allocator = allocator,
            .out = out,
            .dst = base + out.items.len,
            .end = base + out.capacity,
            .inline_stack = .empty,
        };
    }

    fn deinit(self: *Writer) void {
        self.inline_stack.deinit(self.allocator);
    }

    inline fn flush(self: *Writer) void {
        self.out.items.len = @intFromPtr(self.dst) - @intFromPtr(self.out.items.ptr);
    }

    inline fn writtenLen(self: *const Writer) usize {
        return @intFromPtr(self.dst) - @intFromPtr(self.out.items.ptr);
    }

    noinline fn growSlow(self: *Writer, extra: usize) TomlError!void {
        self.flush();
        try self.out.ensureUnusedCapacity(self.allocator, extra);
        const base = self.out.items.ptr;
        self.dst = base + self.out.items.len;
        self.end = base + self.out.capacity;
    }

    inline fn ensure(self: *Writer, extra: usize) TomlError!void {
        if (@intFromPtr(self.end) - @intFromPtr(self.dst) < extra) {
            try self.growSlow(extra);
        }
    }

    inline fn writeByte(self: *Writer, b: u8) TomlError!void {
        try self.ensure(1);
        self.dst[0] = b;
        self.dst += 1;
    }

    inline fn writeSlice(self: *Writer, s: []const u8) TomlError!void {
        try self.ensure(s.len);
        if (s.len > 0) @memcpy(self.dst[0..s.len], s);
        self.dst += s.len;
    }

    inline fn writeKeyUnchecked(self: *Writer, ref: KeyRef) void {
        const s = self.doc.resolveKey(ref);
        if (ref.is_bare) {
            @memcpy(self.dst[0..s.len], s);
            self.dst += s.len;
        } else {
            self.dst = simd.writeQuotedStringRaw(self.dst, s);
        }
    }

    inline fn checkedNeed(len: usize, mult: usize, add: usize) TomlError!usize {
        const scaled = std.math.mul(usize, len, mult) catch return TomlError.OutOfMemory;
        return std.math.add(usize, scaled, add) catch return TomlError.OutOfMemory;
    }

    inline fn writeKey(self: *Writer, ref: KeyRef) TomlError!void {
        const need = if (ref.is_bare) @as(usize, ref.len) else try checkedNeed(ref.len, 6, 34);
        try self.ensure(need);
        self.writeKeyUnchecked(ref);
    }

    fn writeDottedPath(self: *Writer, path: []const KeyRef) TomlError!void {
        for (path, 0..) |seg, i| {
            if (i != 0) try self.writeByte('.');
            try self.writeKey(seg);
        }
    }

    fn isSerializableAot(self: *const Writer, nid: u32) bool {
        const n = self.doc.nodes[nid];
        const tag = n.rawTag();
        if (tag == .array_of_tables) {
            return self.doc.arrays[@intCast(n.payload.u)].items.items.len > 0;
        }
        if (tag != .array) return false;
        const items = self.doc.arrays[@intCast(n.payload.u)].items.items;
        if (items.len == 0) return false;
        for (items) |child| {
            if (self.doc.nodes[child].rawTag() != .table) return false;
        }
        return true;
    }

    inline fn writeScalarNode(self: *Writer, n: Node) TomlError!void {
        switch (n.rawTag()) {
            .bool_false => {
                try self.ensure(5);
                @memcpy(self.dst[0..5], "false");
                self.dst += 5;
            },
            .bool_true => {
                try self.ensure(4);
                @memcpy(self.dst[0..4], "true");
                self.dst += 4;
            },
            .int => {
                try self.ensure(number_fmt.MAX_NUMBER_BYTES);
                self.dst = number_fmt.writeI64(self.dst, n.payload.i);
            },
            .float => {
                try self.ensure(number_fmt.MAX_NUMBER_BYTES);
                self.dst = number_fmt.writeTomlFloat(self.dst, n.payload.f);
            },
            .string => {
                const s = self.doc.resolveString(n);
                if (n.stringIsClean()) {
                    try self.ensure(try checkedNeed(s.len, 1, 2));
                    self.dst = simd.writeCleanStringRaw(self.dst, s);
                } else {
                    try self.ensure(try checkedNeed(s.len, 6, 34));
                    self.dst = simd.writeQuotedStringRaw(self.dst, s);
                }
            },
            .offset_datetime, .local_datetime, .local_date, .local_time => {
                const dt = n.unpackDateTime();
                try self.ensure(datetime.MAX_DATETIME_BYTES);
                self.dst = dt.writeRaw(self.dst);
            },
            else => unreachable,
        }
    }

    const InlineFrame = struct {
        is_table: bool,
        id: u32,
        idx: usize,
    };

    /// Iteratively serialize any node in inline position (arrays & inline tables)
    /// reusing `self.inline_stack` with zero per-array heap allocations.
    fn writeInlineValue(self: *Writer, root_nid: u32) TomlError!void {
        const rn = self.doc.nodes[root_nid];
        switch (rn.rawTag()) {
            .array, .array_of_tables, .table => {},
            else => return self.writeScalarNode(rn),
        }

        self.inline_stack.clearRetainingCapacity();

        if (rn.rawTag() == .table) {
            try self.writeByte('{');
            try self.inline_stack.append(self.allocator, .{ .is_table = true, .id = @intCast(rn.payload.u), .idx = 0 });
        } else {
            try self.writeByte('[');
            try self.inline_stack.append(self.allocator, .{ .is_table = false, .id = @intCast(rn.payload.u), .idx = 0 });
        }

        while (self.inline_stack.items.len > 0) {
            const top = &self.inline_stack.items[self.inline_stack.items.len - 1];
            if (top.is_table) {
                const entries = self.doc.tables[top.id].entries.items;
                if (top.idx >= entries.len) {
                    try self.writeByte('}');
                    _ = self.inline_stack.pop();
                    continue;
                }
                const e = entries[top.idx];
                const need_comma = top.idx != 0;
                top.idx += 1;
                const k_need = if (e.key.is_bare)
                    try checkedNeed(e.key.len, 1, 5)
                else
                    try checkedNeed(e.key.len, 6, 39);
                try self.ensure(k_need);
                if (need_comma) {
                    self.dst[0] = ',';
                    self.dst[1] = ' ';
                    self.dst += 2;
                }
                self.writeKeyUnchecked(e.key);
                self.dst[0] = ' ';
                self.dst[1] = '=';
                self.dst[2] = ' ';
                self.dst += 3;

                const child = self.doc.nodes[e.node_idx];
                switch (child.rawTag()) {
                    .table => {
                        try self.writeByte('{');
                        try self.inline_stack.append(self.allocator, .{ .is_table = true, .id = @intCast(child.payload.u), .idx = 0 });
                    },
                    .array, .array_of_tables => {
                        try self.writeByte('[');
                        try self.inline_stack.append(self.allocator, .{ .is_table = false, .id = @intCast(child.payload.u), .idx = 0 });
                    },
                    else => try self.writeScalarNode(child),
                }
            } else {
                const items = self.doc.arrays[top.id].items.items;
                var pushed = false;
                while (top.idx < items.len) {
                    const need_comma = top.idx != 0;
                    const child = self.doc.nodes[items[top.idx]];
                    top.idx += 1;
                    switch (child.rawTag()) {
                        .int => {
                            try self.ensure(number_fmt.MAX_NUMBER_BYTES + 2);
                            if (need_comma) {
                                self.dst[0] = ',';
                                self.dst[1] = ' ';
                                self.dst += 2;
                            }
                            self.dst = number_fmt.writeI64(self.dst, child.payload.i);
                        },
                        .float => {
                            try self.ensure(number_fmt.MAX_NUMBER_BYTES + 2);
                            if (need_comma) {
                                self.dst[0] = ',';
                                self.dst[1] = ' ';
                                self.dst += 2;
                            }
                            self.dst = number_fmt.writeTomlFloat(self.dst, child.payload.f);
                        },
                        .string => {
                            const s = self.doc.resolveString(child);
                            if (child.stringIsClean()) {
                                try self.ensure(try checkedNeed(s.len, 1, 4));
                                if (need_comma) {
                                    self.dst[0] = ',';
                                    self.dst[1] = ' ';
                                    self.dst += 2;
                                }
                                self.dst = simd.writeCleanStringRaw(self.dst, s);
                            } else {
                                try self.ensure(try checkedNeed(s.len, 6, 36));
                                if (need_comma) {
                                    self.dst[0] = ',';
                                    self.dst[1] = ' ';
                                    self.dst += 2;
                                }
                                self.dst = simd.writeQuotedStringRaw(self.dst, s);
                            }
                        },
                        .table => {
                            if (need_comma) try self.writeSlice(", ");
                            try self.writeByte('{');
                            try self.inline_stack.append(self.allocator, .{ .is_table = true, .id = @intCast(child.payload.u), .idx = 0 });
                            pushed = true;
                            break;
                        },
                        .array, .array_of_tables => {
                            if (need_comma) try self.writeSlice(", ");
                            try self.writeByte('[');
                            try self.inline_stack.append(self.allocator, .{ .is_table = false, .id = @intCast(child.payload.u), .idx = 0 });
                            pushed = true;
                            break;
                        },
                        else => {
                            if (need_comma) try self.writeSlice(", ");
                            try self.writeScalarNode(child);
                        },
                    }
                }
                if (!pushed) {
                    try self.writeByte(']');
                    _ = self.inline_stack.pop();
                }
            }
        }
    }

    const TableFrame = struct {
        table_id: u32,
        next_entry_idx: usize,
        /// When currently iterating elements of an array-of-tables entry at `next_entry_idx - 1`:
        aot_array_id: ?u32 = null,
        aot_elem_idx: usize = 0,
        pushed_path: bool = false,
    };

    fn writeTableDirectKeys(self: *Writer, table_id: u32) TomlError!void {
        const entries = self.doc.tables[table_id].entries.items;
        for (entries) |e| {
            const cn = self.doc.nodes[e.node_idx];
            const tag = cn.rawTag();
            if (tag == .table) continue;
            if ((tag == .array or tag == .array_of_tables) and self.isSerializableAot(e.node_idx)) continue;
            const k_need = if (e.key.is_bare)
                try checkedNeed(e.key.len, 1, 4)
            else
                try checkedNeed(e.key.len, 6, 38);
            try self.ensure(k_need);
            self.writeKeyUnchecked(e.key);
            self.dst[0] = ' ';
            self.dst[1] = '=';
            self.dst[2] = ' ';
            self.dst += 3;
            try self.writeInlineValue(e.node_idx);
            try self.writeByte('\n');
        }
    }

    fn writeDocument(self: *Writer) TomlError!void {
        var path: std.ArrayList(KeyRef) = .empty;
        defer path.deinit(self.allocator);
        var stack: std.ArrayList(TableFrame) = .empty;
        defer stack.deinit(self.allocator);

        // Emit root's direct keys first.
        try self.writeTableDirectKeys(0);
        if (!self.doc.tables[0].has_nested) return;
        try stack.append(self.allocator, .{ .table_id = 0, .next_entry_idx = 0 });

        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];

            // If currently stepping through elements of an array-of-tables:
            if (top.aot_array_id) |aid| {
                const items = self.doc.arrays[aid].items.items;
                if (top.aot_elem_idx < items.len) {
                    const elem_nid = items[top.aot_elem_idx];
                    top.aot_elem_idx += 1;
                    const elem_tid: u32 = @intCast(self.doc.nodes[elem_nid].payload.u);

                    if (self.writtenLen() > 0) try self.writeByte('\n');
                    try self.writeSlice("[[");
                    try self.writeDottedPath(path.items);
                    try self.writeSlice("]]\n");
                    try self.writeTableDirectKeys(elem_tid);

                    if (self.doc.tables[elem_tid].has_nested) {
                        try stack.append(self.allocator, .{
                            .table_id = elem_tid,
                            .next_entry_idx = 0,
                            .pushed_path = false,
                        });
                    }
                    continue;
                }
                // Finished this array-of-tables; pop its key segment from `path`.
                top.aot_array_id = null;
                _ = path.pop();
            }

            const entries = self.doc.tables[top.table_id].entries.items;
            if (top.next_entry_idx >= entries.len) {
                const done = stack.pop().?;
                if (done.pushed_path) _ = path.pop();
                continue;
            }

            const e = entries[top.next_entry_idx];
            top.next_entry_idx += 1;

            const cn = self.doc.nodes[e.node_idx];
            const tag = cn.rawTag();
            if (tag == .table) {
                const child_tid: u32 = @intCast(cn.payload.u);
                try path.append(self.allocator, e.key);
                if (self.writtenLen() > 0) try self.writeByte('\n');
                try self.writeByte('[');
                try self.writeDottedPath(path.items);
                try self.writeSlice("]\n");
                try self.writeTableDirectKeys(child_tid);
                if (self.doc.tables[child_tid].has_nested) {
                    try stack.append(self.allocator, .{
                        .table_id = child_tid,
                        .next_entry_idx = 0,
                        .pushed_path = true,
                    });
                } else {
                    _ = path.pop();
                }
            } else if ((tag == .array or tag == .array_of_tables) and self.isSerializableAot(e.node_idx)) {
                try path.append(self.allocator, e.key);
                top.aot_array_id = @intCast(cn.payload.u);
                top.aot_elem_idx = 0;
            }
        }
    }
};

// ============================================================================
// Unit tests
// ============================================================================

test "Document: basic parse, typed access, and stringify roundtrip" {
    const allocator = std.testing.allocator;
    const src =
        \\title = "TOML Example"
        \\port = 8080
        \\ratio = 3.14
        \\active = true
        \\created = 1979-05-27T07:32:00-07:00
        \\spaced = 1979-05-27 07:32:00Z
        \\ml = """
        \\hello \
        \\   world!"""
        \\raw = '''
        \\line1
        \\line2'''
        \\
        \\[server]
        \\host = "localhost"
        \\
        \\[[fruit]]
        \\name = "apple"
        \\[[fruit]]
        \\name = "banana"
    ;

    var doc = try Document.parse(allocator, src);
    defer doc.deinit();

    const r = doc.root();
    try std.testing.expectEqualStrings("TOML Example", r.get("title").?.asString().?);
    try std.testing.expectEqual(@as(i64, 8080), r.get("port").?.asInt().?);
    try std.testing.expectEqual(@as(f64, 3.14), r.get("ratio").?.asFloat().?);
    try std.testing.expectEqual(true, r.get("active").?.asBool().?);
    try std.testing.expectEqual(ValueTag.offset_datetime, r.get("created").?.tag());
    try std.testing.expectEqual(ValueTag.offset_datetime, r.get("spaced").?.tag());
    try std.testing.expectEqualStrings("hello world!", r.get("ml").?.asString().?);
    try std.testing.expectEqualStrings("line1\nline2", r.get("raw").?.asString().?);

    const out = try doc.stringify(allocator);
    defer allocator.free(out);

    var doc2 = try Document.parse(allocator, out);
    defer doc2.deinit();
    try std.testing.expectEqualStrings("hello world!", doc2.root().get("ml").?.asString().?);
    try std.testing.expectEqual(@as(i64, 8080), doc2.root().get("port").?.asInt().?);
}

test "Document: strict TOML 1.0.0 table redefinition rules" {
    const allocator = std.testing.allocator;
    // Duplicate table header
    try std.testing.expectError(TomlError.DuplicateKey, Document.parse(allocator, "[a]\n[a]\n"));
    // Appending to explicitly defined table via dotted keys
    try std.testing.expectError(TomlError.DuplicateKey, Document.parse(allocator, "[a.b.c]\nz = 9\n[a]\nb.c.t = 1\n"));
    // Opening table already defined by dotted keys
    try std.testing.expectError(TomlError.DuplicateKey, Document.parse(allocator, "[t1]\nt2.t3.v = 0\n[t1.t2]\n"));
    // Mutating sealed inline table
    try std.testing.expectError(TomlError.DuplicateKey, Document.parse(allocator, "a = { b = 1 }\na.c = 2\n"));
    try std.testing.expectError(TomlError.DuplicateKey, Document.parse(allocator, "a = { b = 1 }\n[a.c]\nd = 2\n"));
    // Trailing comma in inline table forbidden in TOML 1.0.0
    try std.testing.expectError(TomlError.UnexpectedToken, Document.parse(allocator, "a = { b = 1, }\n"));
}

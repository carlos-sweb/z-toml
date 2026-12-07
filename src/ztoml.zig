//! A pure-Zig, high-performance, TOML 1.0.0 compliant parser, validator, and
//! serializer with both a native arena-backed `Document` API and a `z-value`
//! `JSValue` bridge.
//!
//! ## Zig-Native API (`Document` / `Value` / `DateTime`)
//! - `Document.parse(allocator, text)` / `Document.parseWithOptions(...)`
//! - `doc.root()` -> `Value` (`get`, `at`, `asInt`, `asFloat`, `asString`,
//!   `asBool`, `asDateTime`, `tableIterator`, `arrayIterator`)
//! - `doc.stringify(allocator)` / `doc.stringifyInto(allocator, &buf)`
//! - `doc.toJSValue(allocator)`
//! - `validate(allocator, text)` / `validateWithOptions(...)`
//!
//! ## `JSValue` Bridge API (compatible with `z-run` and `z-value`)
//! - `parse(allocator, text)` / `parseWithOptions(allocator, text, options)`
//! - `stringify(allocator, value)`

const std = @import("std");

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const datetime = @import("datetime.zig");
pub const document = @import("document.zig");
pub const jsvalue_bridge = @import("jsvalue_bridge.zig");

pub const TomlError = document.TomlError;
pub const DEFAULT_MAX_DEPTH = document.DEFAULT_MAX_DEPTH;
pub const ParseOptions = document.ParseOptions;
pub const Document = document.Document;
pub const Value = document.Value;
pub const ValueTag = document.ValueTag;
pub const Tag = document.Tag;
pub const Node = document.Node;
pub const DateTime = datetime.DateTime;
pub const DateTimeKind = datetime.DateTimeKind;

pub const validate = document.validate;
pub const validateWithOptions = document.validateWithOptions;

pub const parse = jsvalue_bridge.parse;
pub const parseWithOptions = jsvalue_bridge.parseWithOptions;
pub const stringify = jsvalue_bridge.stringify;

test {
    std.testing.refAllDecls(@This());
}

//! Zero-dependency, pure-Zig, SIMD-accelerated TOML 1.0.0 compliant parser,
//! validator, and serializer.
//!
//! ## Zig-Native API (`Document` / `Value` / `DateTime`)
//! - `parse(allocator, text)` / `parseWithOptions(allocator, text, options)`
//! - `doc.root()` -> `Value` (`get`, `at`, `asInt`, `asFloat`, `asString`,
//!   `asBool`, `asDateTime`, `tableIterator`, `arrayIterator`)
//! - `doc.stringify(allocator)` / `doc.stringifyInto(allocator, &buf)`
//! - `validate(allocator, text)` / `validateWithOptions(allocator, text, options)`

const std = @import("std");

pub const simd = @import("simd.zig");
pub const number_parse = @import("number_parse.zig");
pub const number_fmt = @import("number_fmt.zig");
pub const datetime = @import("datetime.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const document = @import("document.zig");

pub const version = "1.0.1";
pub const abi_version: u32 = 1;

pub const TomlError = document.TomlError;
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;
pub const errorToCode = document.errorToCode;
pub const DEFAULT_MAX_DEPTH = document.DEFAULT_MAX_DEPTH;
pub const ParseOptions = document.ParseOptions;
pub const Document = document.Document;
pub const Value = document.Value;
pub const ValueTag = document.ValueTag;
pub const Tag = document.Tag;
pub const Node = document.Node;
pub const DateTime = datetime.DateTime;
pub const DateTimeKind = datetime.DateTimeKind;

pub const parse = Document.parse;
pub const parseWithOptions = Document.parseWithOptions;
pub const validate = document.validate;
pub const validateWithOptions = document.validateWithOptions;

test {
    std.testing.refAllDecls(@This());
}

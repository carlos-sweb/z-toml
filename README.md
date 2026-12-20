# Z-TOML

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![TOML 1.0.0](https://img.shields.io/badge/TOML_1.0.0-100%25_(884%2F884)-brightgreen.svg)](docs/BENCHMARKS.md)
[![API docs](https://img.shields.io/badge/API-Zig_docs-blue.svg)](https://carlos-sweb.github.io/z-toml/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **zero-dependency, pure-Zig, SIMD-accelerated, 100% TOML 1.0.0 compliant** parser, validator, serializer, and standalone C-ABI v1 library in Zig 0.17.0.

- **Zig-native `Document` / `Value` / `DateTime` API** — single-arena DOM with O(1) `deinit()`, 16-byte nodes (including all 4 native TOML temporal types packed losslessly), zero-copy SIMD string scanning, and zero-allocation Schubfach/Eisel-Lemire numeric formatting/parsing.
- **Standalone C-ABI v1 (`libztoml.a` / `libztoml.so` / `ztoml.dll` + `include/ztoml.h`)** — zero-libc static builds, strict C11 header (`-std=c11 -Wall -Wextra -Wpedantic -Werror`), explicit sentinels (`ZTOML_INVALID_INDEX`, `ZTOML_TAG_INVALID`), native `ztoml_datetime_t`, and O(1) table lookup (`ztoml_table_get`).

## Spec Conformance & Highlights

- **100.0% TOML 1.0.0 compliant** — **884 / 884 passing (0 failed)** on the official [`toml-lang/toml-test v2.2.0`](https://github.com/toml-lang/toml-test) suite:
  - `valid tests`: **205 / 205**
  - `encoder tests` (`Document.stringify`): **205 / 205**
  - `invalid tests`: **474 / 474**
- **All 4 string forms:** single-line & multi-line basic (`"..."`, `"""..."""`) and literal (`'...'`, `'''...'''`) with 32-byte SIMD scanning, zero-copy fast paths, 3/4/5-quote closing rules, line-ending backslash trimming, and strict UTF-8 / control-character validation.
- **All 4 native TOML 1.0.0 temporal types:** `offset_datetime`, `local_datetime`, `local_date`, `local_time` (RFC 3339, space separator, leap-year/calendar validation, nanosecond precision, packed losslessly into 16-byte `Node`s).
- **Strict TOML 1.0.0 table & key semantics:** hybrid linear + lazy open-addressing hash tables (O(1) duplicate detection on large tables, zero hash overhead on small tables) and full redefinition state machine.
- **Hardened against adversarial inputs:** fully iterative container parser and serializer with configurable `ParseOptions.max_depth` (`DEFAULT_MAX_DEPTH = 1024`, returning `TomlError.DepthExceeded`), overflow-checked buffer reservations, and OOM leak verification via `std.testing.checkAllAllocationFailures`.

## Benchmarks (10 interleaved rounds, x86_64 AVX2)

Full methodology and baseline comparisons in [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

### Parse (MB/s, best of 10 rounds)

| Corpus | `ztoml_doc` | `tomlc17` (C17) | `toml++` (C++17) | `toml-rs` (Rust) | `go-toml/v2` (Go) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `cargo_workspace` (134 KB) | **145.9** | 35.4 | 72.1 | 34.2 | 19.1 |
| `pyproject_large` (100 KB) | **511.6** | 107.2 | 116.8 | 56.7 | 57.1 |
| `numbers_heavy` (216 KB) | **232.5** | 15.7 | 44.9 | 26.8 | 8.2 |
| `strings_multiline` (256 KB) | **1,227.3** | 124.6 | 273.6 | 128.6 | 57.5 |
| `datetimes_heavy` (214 KB) | **253.9** | 6.5 | 48.6 | 28.4 | 2.3 |
| `small_config` (318 B) | **271.3** *(1,118 ns)* | 70.8 *(4,281 ns)* | 77.0 *(3,940 ns)* | 33.0 *(9,202 ns)* | 32.4 *(9,360 ns)* |

### Stringify (MB/s, best of 10 rounds)

| Corpus | `ztoml_doc` | `toml++` (C++17) | `toml-rs` (Rust) | `go-toml/v2` (Go) |
| --- | ---: | ---: | ---: | ---: |
| `cargo_workspace` | **954.0** | 218.0 | 39.6 | 29.5 |
| `pyproject_large` | **1,319.8** | 218.0 | 49.1 | 69.5 |
| `numbers_heavy` | **328.1** | 145.6 | 41.5 | 9.9 |
| `strings_multiline` | **2,431.0** | 407.1 | 156.9 | 86.5 |
| `datetimes_heavy` | **1,141.3** | 280.1 | 30.5 | 1.9 |
| `small_config` | **816.3** *(372 ns)* | 161.5 *(1,895 ns)* | 37.1 *(8,181 ns)* | 41.2 *(7,364 ns)* |

## Usage

### Zig-Native `Document` API

```zig
const ztoml = @import("ztoml");

var doc = try ztoml.parse(allocator,
    \\title = "z-toml"
    \\created = 2026-01-15T10:30:00Z
    \\
    \\[server]
    \\host = "localhost"
    \\port = 8080
);
defer doc.deinit();

const root = doc.root();
const port = root.get("server").?.get("port").?.asInt().?; // i64 = 8080
const created = root.get("created").?.asDateTime().?;      // DateTime (.offset_datetime)

const toml_bytes = try doc.stringify(allocator);
defer allocator.free(toml_bytes);
```

### Standalone C11 C-ABI v1 (`include/ztoml.h`)

```c
#include "ztoml.h"

ZTomlDocument *doc = ztoml_parse(toml, len);
size_t root = ztoml_doc_root(doc);
size_t srv  = ztoml_table_get(doc, root, "server", 6);
size_t port = ztoml_table_get(doc, srv, "port", 4);
int64_t p   = ztoml_node_i64(doc, port);

ztoml_datetime_t dt;
size_t ts = ztoml_table_get(doc, root, "created", 7);
if (ztoml_node_datetime(doc, ts, &dt)) { /* dt.year, dt.month, ... */ }

ztoml_str_t out = ztoml_stringify(doc);
ztoml_string_free(out);
ztoml_free(doc);
```

## Build, Test & API Documentation

Requires Zig 0.17.0 or newer.

```sh
zig build test
zig build test -Doptimize=ReleaseFast
zig build lib -Dlinkage=both -Doptimize=ReleaseFast
zig build docs
```

[Browse the generated Zig API documentation](https://carlos-sweb.github.io/z-toml/).

## License

MIT

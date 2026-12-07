# z-toml v0.3.0 Benchmarks & Conformance Report

## Environment & Methodology

- **CPU:** Intel(R) Core(TM) i3-10100F @ 3.60 GHz (x86_64 AVX2 / `x86_64_v3`)
- **Compiler / Runtimes:**
  - **z-toml `v0.3.0`** — Zig `0.17.0` (`-Doptimize=ReleaseFast -Dcpu=x86_64_v3`)
  - **tomlc17** (`cktan/tomlc17` `260618`) — GCC C17 (`-O3 -march=native -DNDEBUG`)
  - **toml++** (`marzer/tomlplusplus v3.5.1`) — G++ C++17 (`-O3 -march=native -DNDEBUG`)
  - **toml-rs** (`toml v0.8.23`) — Rust (`--release`, LTO, `RUSTFLAGS="-C target-cpu=native"`)
  - **go-toml/v2** (`v2.2.4`) — Go
- **Protocol:** 10 interleaved rounds via `bench/compare/run.mjs` with rotated engine order per round to cancel thermal/turbo drift. Every run verifies the exact DOM node count checksum against `manifest.json` (`cargo_workspace` 8,784 nodes; `pyproject_large` 4,346; `numbers_heavy` 18,483; `strings_multiline` 1,805; `datetimes_heavy` 7,202; `small_config` 23). Reported figures are best of 10 interleaved rounds.
- **Modes:**
  - `ztoml_doc`: Zig-native arena-backed `Document.parse` / `Document.stringify` (including `deinit()` inside the timed parse loop).
  - `ztoml_gpa` / `ztoml_arn`: `JSValue` bridge (`ztoml.parse` / `ztoml.stringify`) over `c_allocator` vs `ArenaAllocator`.

---

## Official TOML 1.0.0 Spec Conformance (`toml-lang/toml-test v2.2.0`)

`z-toml v0.3.0` passes **100.0% (884 / 884)** of the official TOML 1.0.0 test suite across decoder, encoder (`Document.stringify`), and invalid-input rejection:

| Category | Passed | Failed | Rate |
| --- | ---: | ---: | ---: |
| `valid tests` (decoder) | **205** | **0** | **100.0%** |
| `encoder tests` (`Document.stringify`) | **205** | **0** | **100.0%** |
| `invalid tests` (strict rejection) | **474** | **0** | **100.0%** |
| **Total** | **884** | **0** | **100.0%** |

---

## Parse Throughput (MB/s, best of 10 interleaved rounds — higher is better)

| Corpus | Size | `ztoml_doc` | `ztoml_gpa` | `ztoml_arn` | `tomlc17` (C) | `toml++` (C++) | `toml-rs` (Rust) | `go-toml/v2` (Go) | `ztoml_doc` vs #2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cargo_workspace` | 134 KB | **145.9** | 80.0 | 105.0 | 35.4 | 72.1 | 34.2 | 19.1 | **2.02×** vs `toml++` |
| `pyproject_large` | 100 KB | **511.6** | 177.9 | 229.4 | 107.2 | 116.8 | 56.7 | 57.1 | **4.38×** vs `toml++` |
| `numbers_heavy` | 216 KB | **232.5** | 144.9 | 162.2 | 15.7 | 44.9 | 26.8 | 8.2 | **5.18×** vs `toml++` |
| `strings_multiline` | 256 KB | **1,227.3** | 555.5 | 706.4 | 124.6 | 273.6 | 128.6 | 57.5 | **4.49×** vs `toml++` |
| `datetimes_heavy` | 214 KB | **253.9** | 107.4 | 137.0 | 6.5 | 48.6 | 28.4 | 2.3 | **5.22×** vs `toml++` |
| `small_config` | 318 B | **271.3** | 118.5 | 117.5 | 70.8 | 77.0 | 33.0 | 32.4 | **3.52×** vs `toml++` |

---

## Stringify Throughput (MB/s, best of 10 interleaved rounds — higher is better)

*(Note: `tomlc17` is parser-only and does not ship a TOML serializer.)*

| Corpus | `ztoml_doc` | `ztoml_gpa` | `ztoml_arn` | `toml++` (C++) | `toml-rs` (Rust) | `go-toml/v2` (Go) | `ztoml_doc` vs #2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cargo_workspace` | **954.0** | 576.1 | 598.0 | 218.0 | 39.6 | 29.5 | **4.38×** vs `toml++` |
| `pyproject_large` | **1,319.8** | 678.8 | 732.2 | 218.0 | 49.1 | 69.5 | **6.05×** vs `toml++` |
| `numbers_heavy` | **328.1** | 305.4 | 314.4 | 145.6 | 41.5 | 9.9 | **2.25×** vs `toml++` |
| `strings_multiline` | **2,431.0** | 1,934.5 | 2,355.5 | 407.1 | 156.9 | 86.5 | **5.97×** vs `toml++` |
| `datetimes_heavy` | **1,141.3** | 1,164.2 | **1,253.9** | 280.1 | 30.5 | 1.9 | **4.07×** vs `toml++` |
| `small_config` | **816.3** | 505.3 | 490.8 | 161.5 | 37.1 | 41.2 | **5.05×** vs `toml++` |

---

## Small-Document Latency (`small_config`, 318 B — lower is better)

| Metric | `ztoml_doc` | `ztoml_gpa` | `ztoml_arn` | `tomlc17` | `toml++` | `toml-rs` | `go-toml/v2` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `parse_ns` | **1,118 ns** | 2,560 ns | 2,580 ns | 4,281 ns | 3,940 ns | 9,202 ns | 9,360 ns |
| `stringify_ns` | **372 ns** | 600 ns | 618 ns | n/a | 1,895 ns | 8,181 ns | 7,364 ns |

---

## Improvement Over Baseline (`z-toml v0.2.12` -> `v0.3.0`)

| Corpus | v0.2.12 Parse (`gpa`) | v0.3.0 Parse (`doc`) | Gain | v0.2.12 Stringify (`gpa`) | v0.3.0 Stringify (`doc`) | Gain |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cargo_workspace` | 94.0 MB/s | **145.9 MB/s** | **1.55×** | 274.5 MB/s | **954.0 MB/s** | **3.48×** |
| `pyproject_large` | 153.4 MB/s | **511.6 MB/s** | **3.34×** | 58.5 MB/s | **1,319.8 MB/s** | **22.56×** |
| `numbers_heavy` | 98.9 MB/s | **232.5 MB/s** | **2.35×** | 7.9 MB/s | **328.1 MB/s** | **41.53×** |
| `strings_multiline` | unsupported | **1,227.3 MB/s** | **new** | unsupported | **2,431.0 MB/s** | **new** |
| `datetimes_heavy` | 124.2 MB/s | **253.9 MB/s** | **2.04×** | 285.6 MB/s | **1,141.3 MB/s** | **4.00×** |
| `small_config` | 2,847 ns | **1,118 ns** | **2.55×** | 4,268 ns | **372 ns** | **11.47×** |

---

## Reproduce Locally

Requirements: Zig 0.17+, GCC/G++, Rust/Cargo, Go 1.19+, and Node.js.

```sh
bash bench/compare/prepare.sh && node bench/compare/run.mjs 10
```

Run the official TOML 1.0.0 conformance suite (decoder + encoder):

```sh
./bench/compare/bin/toml-test test -toml=1.0 \
  -decoder=bench/compare/bin/ztoml_tomltest \
  -encoder='bench/compare/bin/ztoml_tomltest --encode'
```

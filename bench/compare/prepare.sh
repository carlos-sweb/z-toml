#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CMP="$ROOT/bench/compare"
DEPS="$CMP/.deps"
BIN="$CMP/bin"
CORPUS="$CMP/corpus"

mkdir -p "$DEPS" "$BIN"

echo "== 1/7 Generate deterministic TOML 1.0.0 corpora"
node "$CMP/gen_corpus.mjs" "$CORPUS"

echo "== 2/7 Fetch & build tomlc17 (C17, -O3 -march=native)"
if [ ! -d "$DEPS/tomlc17" ]; then
  git clone --depth 1 https://github.com/cktan/tomlc17.git "$DEPS/tomlc17"
fi
gcc -O3 -std=c17 -march=native -DNDEBUG \
  -I"$DEPS/tomlc17/src" \
  "$CMP/c_tomlc17/tomlc17_bench.c" "$DEPS/tomlc17/src/tomlc17.c" \
  -o "$BIN/tomlc17_bench"

echo "== 3/7 Fetch & build toml++ (C++17, -O3 -march=native)"
if [ ! -d "$DEPS/tomlplusplus" ]; then
  git clone --depth 1 --branch v3.5.1 https://github.com/marzer/tomlplusplus.git "$DEPS/tomlplusplus"
fi
g++ -O3 -std=c++17 -march=native -DNDEBUG \
  -I"$DEPS/tomlplusplus" \
  "$CMP/cpp_tomlpp/tomlpp_bench.cpp" \
  -o "$BIN/tomlpp_bench"

echo "== 4/7 Build toml-rs (Rust, release + LTO + target-cpu=native)"
( cd "$CMP/rust_toml" && RUSTFLAGS="-C target-cpu=native" cargo build --release )
cp "$CMP/rust_toml/target/release/toml_rs_bench" "$BIN/toml_rs_bench"

echo "== 5/7 Build go-toml/v2 (Go)"
( cd "$CMP/go_toml" && go mod tidy && go build -o "$BIN/go_toml_bench" . )

echo "== 6/7 Fetch & build official toml-lang/toml-test v2.2.0"
if [ ! -d "$DEPS/toml-test" ]; then
  git clone --depth 1 --branch v2.2.0 https://github.com/toml-lang/toml-test.git "$DEPS/toml-test"
fi
( cd "$DEPS/toml-test" && go build -o "$BIN/toml-test" ./cmd/toml-test )

echo "== 7/7 Build z-toml (Zig 0.17, ReleaseFast, x86_64_v3)"
( cd "$ROOT" && zig build xbench tomltest -Doptimize=ReleaseFast -Dcpu=x86_64_v3 )
cp "$ROOT/zig-out/bin/ztoml_xbench" "$BIN/ztoml_xbench"
cp "$ROOT/zig-out/bin/ztoml_tomltest" "$BIN/ztoml_tomltest"

echo "== All TOML benchmark & conformance binaries ready in $BIN"
ls -lh "$BIN"

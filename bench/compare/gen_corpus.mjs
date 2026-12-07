#!/usr/bin/env node
// Generates 6 deterministic TOML 1.0.0 benchmark corpora + manifest.json with
// exact node counts (for mandatory cross-engine checksum verification).

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const outDir = path.resolve(process.argv[2] || 'bench/compare/corpus');
fs.mkdirSync(outDir, { recursive: true });

// Deterministic xorshift64* PRNG
let seed = 0x544f4d4c20260606n;
function nextU64() {
  seed ^= seed >> 12n;
  seed ^= (seed << 25n) & 0xFFFFFFFFFFFFFFFFn;
  seed ^= seed >> 27n;
  return (seed * 0x2545F4914F6CDD1Dn) & 0xFFFFFFFFFFFFFFFFn;
}
function nextInt(max) {
  return Number(nextU64() % BigInt(max));
}

// Each generator returns { text, nodes } where `nodes` is the exact total count
// of TOML values (tables + arrays + scalars, including the root table).

function genCargoWorkspace() {
  const lines = [];
  let nodes = 1; // root table

  lines.push('# Synthetic Cargo-style workspace manifest (~500 KB)');
  lines.push('[workspace]');
  nodes += 1; // workspace table
  lines.push('resolver = "2"');
  nodes += 1;
  lines.push('members = [');
  nodes += 1; // members array
  for (let i = 0; i < 64; i++) {
    lines.push(`  "crates/pkg-${String(i).padStart(3, '0')}",`);
    nodes += 1;
  }
  lines.push(']');
  lines.push('');

  lines.push('[workspace.package]');
  nodes += 1;
  lines.push('version = "0.14.2"');
  lines.push('edition = "2024"');
  lines.push('license = "MIT OR Apache-2.0"');
  lines.push('repository = "https://github.com/example/z-workspace"');
  lines.push('rust-version = "1.82.0"');
  nodes += 5;
  lines.push('');

  lines.push('[workspace.dependencies]');
  nodes += 1;
  const feats = ['std', 'alloc', 'derive', 'serde', 'simd', 'async', 'tls', 'metrics'];
  for (let i = 0; i < 1200; i++) {
    const f1 = feats[i % feats.length];
    const f2 = feats[(i + 3) % feats.length];
    const opt = (i % 5 === 0) ? ', optional = true' : '';
    const extraNodes = (i % 5 === 0) ? 1 : 0;
    const ver = `${1 + (i % 4)}.${i % 20}.${i % 35}`;
    lines.push(
      `dep_${String(i).padStart(4, '0')} = { version = "${ver}", default-features = false, features = ["${f1}", "${f2}"]${opt} }`
    );
    // inline table (1) + version (1) + default-features (1) + features arr (1) + 2 strings (2) + opt
    nodes += 6 + extraNodes;
  }
  lines.push('');

  lines.push('[features]');
  nodes += 1;
  for (let i = 0; i < 120; i++) {
    lines.push(`feat_${i} = ["dep_${String(i * 3).padStart(4, '0')}", "dep_${String(i * 3 + 1).padStart(4, '0')}"]`);
    nodes += 3; // array + 2 strings
  }
  lines.push('');

  // [[bin]] array of tables
  nodes += 1; // bin array
  for (let i = 0; i < 150; i++) {
    lines.push('[[bin]]');
    nodes += 1; // element table
    lines.push(`name = "worker-${i}"`);
    lines.push(`path = "src/bin/worker_${i}.rs"`);
    lines.push(`doc = ${(i % 2 === 0) ? 'true' : 'false'}`);
    lines.push(`required-features = ["feat_${i % 120}"]`);
    nodes += 5; // 3 scalars + array + 1 string
    lines.push('');
  }

  lines.push('[profile.release]');
  nodes += 2; // profile + release
  lines.push('opt-level = 3');
  lines.push('lto = "thin"');
  lines.push('codegen-units = 1');
  lines.push('debug = false');
  lines.push('strip = true');
  nodes += 5;

  return { text: lines.join('\n') + '\n', nodes };
}

function genPyprojectLarge() {
  const lines = [];
  let nodes = 1; // root

  lines.push('# Synthetic pyproject / service config with heavy comments and arrays');
  lines.push('[project]');
  nodes += 1;
  lines.push('name = "analytics-platform"');
  lines.push('version = "3.8.1"');
  lines.push('requires-python = ">=3.11"');
  nodes += 3;
  lines.push('');

  // [tool] implicit parent
  nodes += 1;
  for (let s = 0; s < 140; s++) {
    lines.push(`# Configuration section for service ${s}`);
    lines.push(`[tool.service_${String(s).padStart(3, '0')}]`);
    nodes += 1;
    lines.push(`enabled = ${(s % 3 !== 0) ? 'true' : 'false'}`);
    lines.push(`host = "svc-${s}.internal.example.net"`);
    lines.push(`port = ${8000 + s}`);
    lines.push(`timeout_ms = ${500 + (s % 15) * 100}`);
    lines.push(`log_path = '/var/log/platform/svc_${s}/output.log'`);
    lines.push('tags = [');
    lines.push('  # Environment tags');
    for (let t = 0; t < 16; t++) {
      lines.push(`  "tag_${s}_${t}", # item ${t}`);
    }
    lines.push(']');
    // 5 scalars + 1 array + 16 strings
    nodes += 22;

    lines.push(`[tool.service_${String(s).padStart(3, '0')}.limits]`);
    nodes += 1;
    lines.push(`max_connections = ${100 + s * 4}`);
    lines.push(`burst_ratio = ${(1.25 + (s % 10) * 0.1).toFixed(2)}`);
    lines.push(`retry_backoff = [${10 + s}, ${50 + s}, ${250 + s}, ${1000 + s}]`);
    // 2 scalars + 1 array + 4 ints
    nodes += 7;
    lines.push('');
  }

  return { text: lines.join('\n') + '\n', nodes };
}

function genNumbersHeavy() {
  const lines = [];
  let nodes = 1; // root

  lines.push('# Numeric-heavy TOML: ints with underscores, hex/oct/bin, floats');
  lines.push('[scalars]');
  nodes += 1;
  for (let i = 0; i < 600; i++) {
    const sign = (i % 3 === 0) ? '-' : '';
    const v = 1000000 + nextInt(900000000);
    const s = String(v);
    const withUs = s.slice(0, 3) + '_' + s.slice(3, 6) + '_' + s.slice(6);
    lines.push(`dec_${i} = ${sign}${withUs}`);
    lines.push(`hex_${i} = 0x${(0x100000 + i * 7919).toString(16).toUpperCase()}`);
    lines.push(`oct_${i} = 0o${(0o10000 + i * 17).toString(8)}`);
    lines.push(`bin_${i} = 0b${(0b101010101010 + (i % 1024)).toString(2)}`);
    const fl = ((nextInt(2000000) - 1000000) / 10000.0).toFixed(6);
    lines.push(`flt_${i} = ${fl}`);
    nodes += 5;
  }
  lines.push('');

  lines.push('[matrices]');
  nodes += 1;
  for (let r = 0; r < 120; r++) {
    const row = [];
    for (let c = 0; c < 128; c++) {
      const val = ((nextInt(3600000) - 1800000) / 10000.0).toFixed(4);
      row.push(val);
    }
    lines.push(`row_${String(r).padStart(3, '0')} = [${row.join(', ')}]`);
    nodes += 1 + 128;
  }

  return { text: lines.join('\n') + '\n', nodes };
}

function genStringsMultiline() {
  const lines = [];
  let nodes = 1; // root

  lines.push('# Basic, literal, and multi-line basic/literal strings (TOML 1.0.0)');
  lines.push('[basic]');
  nodes += 1;
  for (let i = 0; i < 600; i++) {
    lines.push(
      `b_${i} = "line1\\nline2\\t\\"quoted\\"\\\\path\\u00e9\\U0001F600 item=${i} ascii_run_abcdefghijklmnopqrstuvwxyz0123456789"`
    );
    nodes += 1;
  }
  lines.push('');

  lines.push('[literal]');
  nodes += 1;
  for (let i = 0; i < 600; i++) {
    lines.push(
      `l_${i} = 'C:\\Users\\dev_${i}\\projects\\z-toml\\src\\document.zig -- raw verbatim string 0123456789abcdefghijklmnopqrstuvwxyz'`
    );
    nodes += 1;
  }
  lines.push('');

  lines.push('[ml_basic]');
  nodes += 1;
  for (let i = 0; i < 300; i++) {
    lines.push(`mb_${i} = """`);
    lines.push(`First line of multi-line basic string #${i} with "inline quotes" and \\t tab.`);
    lines.push(`Line ending backslash trims \\`);
    lines.push(`    indentation cleanly in TOML 1.0.0 (record ${i}).`);
    lines.push(`Third line with unicode \\u0041\\u00e9 and trailing quotes ""."""`);
    nodes += 1;
  }
  lines.push('');

  lines.push('[ml_literal]');
  nodes += 1;
  for (let i = 0; i < 300; i++) {
    lines.push(`ml_${i} = '''`);
    lines.push(`Raw regex pattern #${i}: ^([a-z0-9_\\.-]+)@([\\da-z\\.-]+)\\.([a-z\\.]{2,6})$`);
    lines.push(`No escapes processed: \\n \\t \\u0041 ''two quotes'' stay verbatim.`);
    lines.push(`'''`);
    nodes += 1;
  }

  return { text: lines.join('\n') + '\n', nodes };
}

function genDatetimesHeavy() {
  const lines = [];
  let nodes = 1; // root

  lines.push('# All 4 TOML 1.0.0 native date/time types');
  lines.push('[events]');
  nodes += 1;
  const offsets = ['Z', '+00:00', '-03:00', '+05:30', '-07:00', '+09:00'];
  for (let i = 0; i < 1800; i++) {
    const yr = 2000 + (i % 27);
    const mo = String(1 + (i % 12)).padStart(2, '0');
    const dy = String(1 + (i % 28)).padStart(2, '0');
    const hr = String(i % 24).padStart(2, '0');
    const mn = String((i * 7) % 60).padStart(2, '0');
    const sc = String((i * 13) % 60).padStart(2, '0');
    const ns = String((i * 123457) % 1000000).padStart(6, '0');
    const tz = offsets[i % offsets.length];
    lines.push(`odt_${i} = ${yr}-${mo}-${dy}T${hr}:${mn}:${sc}.${ns}${tz}`);
    lines.push(`ldt_${i} = ${yr}-${mo}-${dy}T${hr}:${mn}:${sc}`);
    lines.push(`ld_${i} = ${yr}-${mo}-${dy}`);
    lines.push(`lt_${i} = ${hr}:${mn}:${sc}.${ns}`);
    nodes += 4;
  }

  return { text: lines.join('\n') + '\n', nodes };
}

function genSmallConfig() {
  const text = [
    'name = "edge-gateway"',
    'version = "2.4.1"',
    'debug = false',
    '',
    '[server]',
    'host = "0.0.0.0"',
    'port = 8443',
    'workers = 8',
    'timeout = 12.5',
    '',
    '[database]',
    'url = "postgres://app@db.internal:5432/prod"',
    'pool_size = 32',
    'ssl = true',
    '',
    '[[endpoints]]',
    'path = "/v1/health"',
    'methods = ["GET", "HEAD"]',
    '',
    '[[endpoints]]',
    'path = "/v1/ingest"',
    'methods = ["POST"]',
    '',
  ].join('\n');
  // root(1) + 3 root scalars + server(1)+4 + database(1)+3 + endpoints_arr(1)
  // + ep0(1)+path(1)+methods_arr(1)+2 + ep1(1)+path(1)+methods_arr(1)+1 = 23
  return { text, nodes: 23 };
}

const CASES = [
  ['cargo_workspace', genCargoWorkspace],
  ['pyproject_large', genPyprojectLarge],
  ['numbers_heavy', genNumbersHeavy],
  ['strings_multiline', genStringsMultiline],
  ['datetimes_heavy', genDatetimesHeavy],
  ['small_config', genSmallConfig],
];

const manifest = { generated: new Date().toISOString(), cases: {} };
for (const [id, fn] of CASES) {
  const { text, nodes } = fn();
  const buf = Buffer.from(text, 'utf8');
  const sha = crypto.createHash('sha256').update(buf).digest('hex').slice(0, 12);
  fs.writeFileSync(path.join(outDir, `${id}.toml`), buf);
  manifest.cases[id] = { bytes: buf.length, nodes, sha256: sha };
  console.log(`${id.padEnd(20)} ${String(buf.length).padStart(8)} B  nodes=${String(nodes).padStart(8)}  sha256=${sha}`);
}
fs.writeFileSync(path.join(outDir, 'manifest.json'), JSON.stringify(manifest, null, 2) + '\n');

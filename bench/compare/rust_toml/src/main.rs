use std::env;
use std::fs;
use std::hint::black_box;
use std::time::Instant;
use toml::Value;

const CASE_IDS: [&str; 6] = [
    "cargo_workspace",
    "pyproject_large",
    "numbers_heavy",
    "strings_multiline",
    "datetimes_heavy",
    "small_config",
];

fn count_nodes(v: &Value) -> u64 {
    match v {
        Value::Array(arr) => {
            let mut n: u64 = 1;
            for item in arr {
                n += count_nodes(item);
            }
            n
        }
        Value::Table(tbl) => {
            let mut n: u64 = 1;
            for (_, val) in tbl {
                n += count_nodes(val);
            }
            n
        }
        _ => 1,
    }
}

fn median(samples: &mut [f64; 5]) -> f64 {
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
    samples[2]
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let corpus_dir = args
        .get(1)
        .map(|s| s.as_str())
        .unwrap_or("bench/compare/corpus");

    print!("{{\"engine\":\"toml_rs\",\"version\":\"0.8\",\"cases\":{{");

    for (idx, cid) in CASE_IDS.iter().enumerate() {
        let path = format!("{}/{}.toml", corpus_dir, cid);
        let input = fs::read_to_string(&path).expect("read corpus");

        let is_small = input.len() < 4096;
        let parse_iters: usize = if is_small {
            10_000
        } else if input.len() < 500_000 {
            12
        } else {
            6
        };
        let str_iters: usize = if is_small {
            10_000
        } else if input.len() < 500_000 {
            12
        } else {
            6
        };

        let warm: toml::Table = input.parse().expect("toml-rs parse failed");
        let checksum = count_nodes(&Value::Table(warm.clone()));
        let warm_str = toml::to_string(&warm).expect("toml-rs stringify failed");
        let str_bytes = warm_str.len();

        let mut parse_samples = [0.0f64; 5];
        for slot in &mut parse_samples {
            let t0 = Instant::now();
            for _ in 0..parse_iters {
                let t: toml::Table = black_box(&input).parse().unwrap();
                black_box(t);
            }
            *slot = t0.elapsed().as_nanos() as f64 / parse_iters as f64;
        }
        let parse_ns = median(&mut parse_samples);
        let parse_mbps = (input.len() as f64 / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        let mut str_samples = [0.0f64; 5];
        for slot in &mut str_samples {
            let t0 = Instant::now();
            for _ in 0..str_iters {
                let s = toml::to_string(black_box(&warm)).unwrap();
                black_box(s);
            }
            *slot = t0.elapsed().as_nanos() as f64 / str_iters as f64;
        }
        let str_ns = median(&mut str_samples);
        let str_mbps = (str_bytes as f64 / (1024.0 * 1024.0)) / (str_ns / 1e9);

        if idx != 0 {
            print!(",");
        }
        print!(
            "\"{}\":{{\"bytes\":{},\"parse_mbps\":{:.2},\"parse_ns\":{:.1},\"stringify_mbps\":{:.2},\"stringify_ns\":{:.1},\"stringify_bytes\":{},\"checksum\":{}}}",
            cid, input.len(), parse_mbps, parse_ns, str_mbps, str_ns, str_bytes, checksum
        );
    }

    println!("}}}}");
}

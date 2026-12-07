// toml++ (C++17) benchmark harness following the common JSON stdout protocol.
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#define TOML_EXCEPTIONS 1
#include "toml.hpp"

static const char* CASE_IDS[] = {
    "cargo_workspace",
    "pyproject_large",
    "numbers_heavy",
    "strings_multiline",
    "datetimes_heavy",
    "small_config",
};

static uint64_t now_ns() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

static uint64_t count_nodes(const toml::node& node) {
    if (const auto* tbl = node.as_table()) {
        uint64_t n = 1;
        for (const auto& [k, v] : *tbl) {
            (void)k;
            n += count_nodes(v);
        }
        return n;
    }
    if (const auto* arr = node.as_array()) {
        uint64_t n = 1;
        for (const auto& elem : *arr) {
            n += count_nodes(elem);
        }
        return n;
    }
    return 1;
}

int main(int argc, char** argv) {
    std::string corpus_dir = (argc > 1) ? argv[1] : "bench/compare/corpus";
    std::printf("{\"engine\":\"toml++\",\"version\":\"%d.%d.%d\",\"cases\":{",
                TOML_LIB_MAJOR, TOML_LIB_MINOR, TOML_LIB_PATCH);

    for (int i = 0; i < 6; i++) {
        std::string path = corpus_dir + "/" + CASE_IDS[i] + ".toml";
        std::ifstream f(path, std::ios::binary);
        if (!f) {
            std::fprintf(stderr, "cannot open %s\n", path.c_str());
            return 1;
        }
        std::string input((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());

        bool is_small = input.size() < 4096;
        int parse_iters = is_small ? 15000 : (input.size() < 500000 ? 15 : 8);
        int str_iters = is_small ? 15000 : (input.size() < 500000 ? 15 : 8);

        toml::table warm = toml::parse(input);
        uint64_t checksum = count_nodes(warm);
        std::ostringstream warm_ss;
        warm_ss << warm;
        size_t str_bytes = warm_ss.str().size();

        double parse_samples[5];
        for (int s = 0; s < 5; s++) {
            uint64_t t0 = now_ns();
            for (int it = 0; it < parse_iters; it++) {
                toml::table tbl = toml::parse(input);
                volatile size_t sz = tbl.size();
                (void)sz;
            }
            parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
        }
        std::sort(parse_samples, parse_samples + 5);
        double parse_ns = parse_samples[2];
        double parse_mbps = ((double)input.size() / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        double str_samples[5];
        for (int s = 0; s < 5; s++) {
            uint64_t t0 = now_ns();
            for (int it = 0; it < str_iters; it++) {
                std::ostringstream ss;
                ss << warm;
                std::string out = ss.str();
                volatile size_t sz = out.size();
                (void)sz;
            }
            str_samples[s] = (double)(now_ns() - t0) / (double)str_iters;
        }
        std::sort(str_samples, str_samples + 5);
        double str_ns = str_samples[2];
        double str_mbps = ((double)str_bytes / (1024.0 * 1024.0)) / (str_ns / 1e9);

        if (i != 0) std::putchar(',');
        std::printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,"
                    "\"stringify_mbps\":%.2f,\"stringify_ns\":%.1f,\"stringify_bytes\":%zu,\"checksum\":%llu}",
                    CASE_IDS[i], input.size(), parse_mbps, parse_ns, str_mbps, str_ns, str_bytes,
                    (unsigned long long)checksum);
    }
    std::printf("}}\n");
    return 0;
}

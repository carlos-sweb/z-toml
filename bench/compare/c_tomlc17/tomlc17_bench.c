/* tomlc17 (C17) benchmark harness following the common JSON stdout protocol. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include "tomlc17.h"

static const char *CASE_IDS[] = {
    "cargo_workspace",
    "pyproject_large",
    "numbers_heavy",
    "strings_multiline",
    "datetimes_heavy",
    "small_config",
};
#define NUM_CASES 6

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) exit(1);
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) exit(1);
    buf[sz] = '\0';
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static uint64_t count_nodes(const toml_datum_t *d) {
    if (d->type == TOML_ARRAY) {
        uint64_t n = 1;
        for (int32_t i = 0; i < d->u.arr.size; i++) {
            n += count_nodes(&d->u.arr.elem[i]);
        }
        return n;
    }
    if (d->type == TOML_TABLE) {
        uint64_t n = 1;
        for (int32_t i = 0; i < d->u.tab.size; i++) {
            n += count_nodes(&d->u.tab.value[i]);
        }
        return n;
    }
    return 1;
}

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

int main(int argc, char **argv) {
    const char *corpus_dir = (argc > 1) ? argv[1] : "bench/compare/corpus";
    printf("{\"engine\":\"tomlc17\",\"version\":\"%s\",\"cases\":{", TOMLC17_RELEASE_AFTER);

    for (int i = 0; i < NUM_CASES; i++) {
        char path[512];
        snprintf(path, sizeof(path), "%s/%s.toml", corpus_dir, CASE_IDS[i]);
        size_t len = 0;
        char *buf = read_file(path, &len);

        int is_small = len < 4096;
        int parse_iters = is_small ? 20000 : (len < 500000 ? 20 : 12);

        toml_result_t warm = toml_parse(buf, (int)len);
        if (!warm.ok) {
            fprintf(stderr, "tomlc17 parse failed on %s: %s\n", CASE_IDS[i], warm.errmsg);
            return 1;
        }
        uint64_t checksum = count_nodes(&warm.toptab);
        toml_free(warm);

        double parse_samples[5];
        for (int s = 0; s < 5; s++) {
            uint64_t t0 = now_ns();
            for (int it = 0; it < parse_iters; it++) {
                toml_result_t r = toml_parse(buf, (int)len);
                if (!r.ok) return 1;
                toml_free(r);
            }
            parse_samples[s] = (double)(now_ns() - t0) / (double)parse_iters;
        }
        qsort(parse_samples, 5, sizeof(double), cmp_double);
        double parse_ns = parse_samples[2];
        double parse_mbps = ((double)len / (1024.0 * 1024.0)) / (parse_ns / 1e9);

        free(buf);

        if (i != 0) putchar(',');
        printf("\"%s\":{\"bytes\":%zu,\"parse_mbps\":%.2f,\"parse_ns\":%.1f,"
               "\"stringify_mbps\":null,\"stringify_ns\":null,\"stringify_bytes\":null,\"checksum\":%llu}",
               CASE_IDS[i], len, parse_mbps, parse_ns, (unsigned long long)checksum);
    }
    printf("}}\n");
    return 0;
}

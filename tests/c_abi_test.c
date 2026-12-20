#include "ztoml.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                               \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            abort();                                                              \
        }                                                                         \
    } while (0)

static int str_eq(ztoml_str_t s, const char *expected) {
    size_t elen = strlen(expected);
    return s.ptr != NULL && s.len == elen && memcmp(s.ptr, expected, elen) == 0;
}

int main(void) {
    CHECK(ztoml_abi_version() == 1);
    printf("z-toml C-ABI v%u (%s)\n", ztoml_abi_version(), ztoml_version());

    const char *toml =
        "name = \"z-toml\"\n"
        "empty = \"\"\n"
        "\"\" = \"empty_key_val\"\n"
        "port = 8080\n"
        "ratio = 3.14\n"
        "active = true\n"
        "released = 2024-02-29T14:30:15.5-03:00\n"
        "day = 1979-05-27\n"
        "tags = [\"zig\", \"simd\"]\n"
        "\n"
        "[server]\n"
        "host = \"localhost\"\n";

    CHECK(ztoml_validate(toml, strlen(toml)));
    CHECK(!ztoml_validate("= 1\n", 4));
    CHECK(!ztoml_validate(NULL, 5));

    ZTomlDocument *doc = ztoml_parse(toml, strlen(toml));
    CHECK(doc != NULL);

    size_t root = ztoml_doc_root(doc);
    CHECK(root != ZTOML_INVALID_INDEX);
    CHECK(ztoml_node_tag(doc, root) == ZTOML_TAG_TABLE);
    CHECK(ztoml_node_len(doc, root) == 10);

    /* Lookup by key */
    size_t name_idx = ztoml_table_get(doc, root, "name", 4);
    CHECK(name_idx != ZTOML_INVALID_INDEX);
    CHECK(ztoml_node_tag(doc, name_idx) == ZTOML_TAG_STRING);
    CHECK(str_eq(ztoml_node_str(doc, name_idx), "z-toml"));

    /* Empty string vs NULL/missing */
    size_t empty_idx = ztoml_table_get(doc, root, "empty", 5);
    CHECK(empty_idx != ZTOML_INVALID_INDEX);
    ztoml_str_t empty_val = ztoml_node_str(doc, empty_idx);
    CHECK(empty_val.ptr != NULL && empty_val.len == 0);

    size_t ek_idx = ztoml_table_get(doc, root, "", 0);
    CHECK(ek_idx != ZTOML_INVALID_INDEX);
    CHECK(str_eq(ztoml_node_str(doc, ek_idx), "empty_key_val"));
    ztoml_str_t k2 = ztoml_table_key_at(doc, root, 2);
    CHECK(k2.ptr != NULL && k2.len == 0);

    CHECK(ztoml_table_get(doc, root, "missing", 7) == ZTOML_INVALID_INDEX);
    CHECK(ztoml_table_get(doc, root, NULL, 4) == ZTOML_INVALID_INDEX);

    /* Scalars */
    size_t port_idx = ztoml_table_get(doc, root, "port", 4);
    CHECK(ztoml_node_tag(doc, port_idx) == ZTOML_TAG_INT);
    CHECK(ztoml_node_i64(doc, port_idx) == 8080);
    CHECK(ztoml_node_f64(doc, port_idx) == 8080.0);

    size_t ratio_idx = ztoml_table_get(doc, root, "ratio", 5);
    CHECK(ztoml_node_tag(doc, ratio_idx) == ZTOML_TAG_FLOAT);
    CHECK(fabs(ztoml_node_f64(doc, ratio_idx) - 3.14) < 1e-12);

    size_t act_idx = ztoml_table_get(doc, root, "active", 6);
    CHECK(ztoml_node_tag(doc, act_idx) == ZTOML_TAG_BOOL);
    CHECK(ztoml_node_bool(doc, act_idx) == true);

    /* DateTime */
    size_t rel_idx = ztoml_table_get(doc, root, "released", 8);
    CHECK(ztoml_node_tag(doc, rel_idx) == ZTOML_TAG_OFFSET_DATETIME);
    ztoml_datetime_t dt;
    CHECK(ztoml_node_datetime(doc, rel_idx, &dt));
    CHECK(dt.kind == ZTOML_DT_OFFSET_DATETIME);
    CHECK(dt.year == 2024 && dt.month == 2 && dt.day == 29);
    CHECK(dt.hour == 14 && dt.minute == 30 && dt.second == 15);
    CHECK(dt.frac_digits == 1 && dt.nanosecond == 500000000u);
    CHECK(!dt.is_utc_z && dt.offset_minutes == -180);
    CHECK(!ztoml_node_datetime(doc, port_idx, &dt));
    CHECK(!ztoml_node_datetime(doc, rel_idx, NULL));

    size_t day_idx = ztoml_table_get(doc, root, "day", 3);
    CHECK(ztoml_node_tag(doc, day_idx) == ZTOML_TAG_LOCAL_DATE);
    CHECK(ztoml_node_datetime(doc, day_idx, &dt));
    CHECK(dt.kind == ZTOML_DT_LOCAL_DATE && dt.year == 1979 && dt.month == 5 && dt.day == 27);

    /* Array & nested table */
    size_t tags_idx = ztoml_table_get(doc, root, "tags", 4);
    CHECK(ztoml_node_tag(doc, tags_idx) == ZTOML_TAG_ARRAY);
    CHECK(ztoml_node_len(doc, tags_idx) == 2);
    CHECK(str_eq(ztoml_node_str(doc, ztoml_array_at(doc, tags_idx, 0)), "zig"));
    CHECK(str_eq(ztoml_node_str(doc, ztoml_array_at(doc, tags_idx, 1)), "simd"));
    CHECK(ztoml_array_at(doc, tags_idx, 2) == ZTOML_INVALID_INDEX);

    size_t srv_idx = ztoml_table_get(doc, root, "server", 6);
    CHECK(ztoml_node_tag(doc, srv_idx) == ZTOML_TAG_TABLE);
    CHECK(str_eq(ztoml_node_str(doc, ztoml_table_get(doc, srv_idx, "host", 4)), "localhost"));

    /* Index traversal + OOB guards */
    CHECK(str_eq(ztoml_table_key_at(doc, root, 0), "name"));
    CHECK(ztoml_table_val_at(doc, root, 0) == name_idx);
    CHECK(ztoml_table_key_at(doc, root, 99).ptr == NULL);
    CHECK(ztoml_table_val_at(doc, root, 99) == ZTOML_INVALID_INDEX);

    /* Stringify + NULL/OOB sentinels */
    ztoml_str_t dumped = ztoml_stringify(doc);
    CHECK(dumped.ptr != NULL && dumped.len > 0);
    ztoml_string_free(dumped);

    ztoml_str_t null_dump = ztoml_stringify(NULL);
    CHECK(null_dump.ptr == NULL && null_dump.len == 0);
    ztoml_string_free(null_dump);

    ZTomlDocument *edoc = ztoml_parse("", 0);
    CHECK(edoc != NULL);
    ztoml_str_t edump = ztoml_stringify(edoc);
    CHECK(edump.ptr != NULL && edump.len == 0);
    ztoml_string_free(edump);
    ztoml_free(edoc);

    CHECK(ztoml_node_tag(NULL, 0) == ZTOML_TAG_INVALID);
    CHECK(ztoml_node_tag(doc, ZTOML_INVALID_INDEX) == ZTOML_TAG_INVALID);
    CHECK(ztoml_node_str(doc, port_idx).ptr == NULL);
    CHECK(ztoml_node_str(doc, ZTOML_INVALID_INDEX).ptr == NULL);
    CHECK(ztoml_doc_root(NULL) == ZTOML_INVALID_INDEX);
    CHECK(ztoml_parse(NULL, 10) == NULL);

    ztoml_free(doc);

    /* Depth option enforcement + thread-local error diagnostics */
    CHECK(ztoml_parse_opts("a = [[[1]]]", 11, 2) == NULL);
    CHECK(ztoml_last_error_code() == ZTOML_ERR_DEPTH_EXCEEDED);
    CHECK(strcmp(ztoml_error_name(ZTOML_ERR_DEPTH_EXCEEDED), "DEPTH_EXCEEDED") == 0);
    CHECK(strstr(ztoml_last_error_message(), "DEPTH_EXCEEDED") != NULL);
    ztoml_error_info_t einfo;
    CHECK(ztoml_last_error_info(&einfo));
    CHECK(einfo.code == ZTOML_ERR_DEPTH_EXCEEDED);
    CHECK(strcmp(einfo.name, "DEPTH_EXCEEDED") == 0);
    CHECK(einfo.line == 1 && einfo.column >= 1);
    CHECK(!ztoml_last_error_info(NULL));

    /* Validate populates last error on failure and clears on success */
    const char *dup = "port = 80\nport = 90\n";
    CHECK(!ztoml_validate(dup, strlen(dup)));
    CHECK(ztoml_last_error_info(&einfo));
    CHECK(einfo.code == ZTOML_ERR_DUPLICATE_KEY);
    CHECK(strcmp(einfo.name, "DUPLICATE_KEY") == 0);
    CHECK(einfo.line == 2);

    const char *bad_dt = "d = 2024-02-30\n";
    CHECK(ztoml_parse(bad_dt, strlen(bad_dt)) == NULL);
    CHECK(ztoml_last_error_code() == ZTOML_ERR_INVALID_DATETIME);
    CHECK(strcmp(ztoml_error_name(ZTOML_ERR_INVALID_DATETIME), "INVALID_DATETIME") == 0);

    CHECK(!ztoml_validate(NULL, 5));
    CHECK(ztoml_last_error_code() == ZTOML_ERR_INVALID_ARGUMENT);

    CHECK(ztoml_stringify(NULL).ptr == NULL);
    CHECK(ztoml_last_error_code() == ZTOML_ERR_INVALID_ARGUMENT);

    ZTomlDocument *d_ok = ztoml_parse_opts("a = [[[1]]]", 11, 8);
    CHECK(d_ok != NULL);
    CHECK(ztoml_last_error_code() == ZTOML_ERR_OK);
    CHECK(!ztoml_last_error_info(&einfo));
    CHECK(einfo.code == ZTOML_ERR_OK && strcmp(einfo.name, "OK") == 0);
    ztoml_free(d_ok);

    printf("z-toml C-ABI assertions OK!\n");
    return 0;
}

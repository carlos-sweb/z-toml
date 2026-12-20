#ifndef ZTOML_H
#define ZTOML_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZTomlDocument ZTomlDocument;

typedef struct {
    const char *ptr;
    size_t len;
} ztoml_str_t;

typedef enum {
    ZTOML_TAG_BOOL            = 0,
    ZTOML_TAG_INT             = 1,
    ZTOML_TAG_FLOAT           = 2,
    ZTOML_TAG_STRING          = 3,
    ZTOML_TAG_OFFSET_DATETIME = 4,
    ZTOML_TAG_LOCAL_DATETIME  = 5,
    ZTOML_TAG_LOCAL_DATE      = 6,
    ZTOML_TAG_LOCAL_TIME      = 7,
    ZTOML_TAG_ARRAY           = 8,
    ZTOML_TAG_TABLE           = 9
} ztoml_tag_t;

typedef enum {
    ZTOML_DT_OFFSET_DATETIME = 0,
    ZTOML_DT_LOCAL_DATETIME  = 1,
    ZTOML_DT_LOCAL_DATE      = 2,
    ZTOML_DT_LOCAL_TIME      = 3
} ztoml_datetime_kind_t;

typedef struct {
    uint8_t  kind;           /* ztoml_datetime_kind_t */
    uint8_t  month;          /* 1..12 (0 for local_time) */
    uint8_t  day;            /* 1..31 (0 for local_time) */
    uint8_t  hour;           /* 0..23 */
    uint8_t  minute;         /* 0..59 */
    uint8_t  second;         /* 0..60 */
    uint8_t  frac_digits;    /* 0..9 */
    bool     is_utc_z;       /* true if 'Z'/'z' for offset_datetime */
    uint16_t year;           /* 0000..9999 (0 for local_time) */
    int16_t  offset_minutes; /* -1439..+1439 when !is_utc_z */
    uint32_t nanosecond;     /* 0..999_999_999 */
} ztoml_datetime_t;

#define ZTOML_INVALID_INDEX ((size_t)-1)
#define ZTOML_TAG_INVALID   ((uint32_t)0xFFFFFFFFu)

uint32_t ztoml_abi_version(void);
const char *ztoml_version(void);

/* Validate TOML 1.0.0 input without returning a DOM. Returns false on invalid input or NULL with len > 0. */
bool ztoml_validate(const char *input, size_t input_len);

/* Parse a TOML 1.0.0 document. Returns NULL on syntax/UTF-8/OOM error. */
ZTomlDocument *ztoml_parse(const char *input, size_t input_len);
/* Pass 0 for max_depth to use library default (1024). */
ZTomlDocument *ztoml_parse_opts(const char *input, size_t input_len, uint32_t max_depth);
void ztoml_free(ZTomlDocument *doc);

/* Serialize document to TOML 1.0.0.
 * Returns {NULL, 0} if doc is NULL or allocation fails; returns non-NULL empty slice for an empty document.
 * Free owned result with ztoml_string_free(). */
ztoml_str_t ztoml_stringify(const ZTomlDocument *doc);
void ztoml_string_free(ztoml_str_t s);

/* Root table node index, or ZTOML_INVALID_INDEX if doc is NULL. */
size_t ztoml_doc_root(const ZTomlDocument *doc);

/* Node inspection (all returned ztoml_str_t are BORROWED until ztoml_free(doc)) */
/* Returns one of ztoml_tag_t, or ZTOML_TAG_INVALID if doc is NULL or idx out of range. */
uint32_t ztoml_node_tag(const ZTomlDocument *doc, size_t idx);
bool ztoml_node_bool(const ZTomlDocument *doc, size_t idx);
int64_t ztoml_node_i64(const ZTomlDocument *doc, size_t idx);
double ztoml_node_f64(const ZTomlDocument *doc, size_t idx);
/* Returns {NULL, 0} on NULL doc, OOB idx, or non-string node; ptr != NULL && len == 0 for "". */
ztoml_str_t ztoml_node_str(const ZTomlDocument *doc, size_t idx);
/* Populates *out and returns true for any temporal node; returns false otherwise. */
bool ztoml_node_datetime(const ZTomlDocument *doc, size_t idx, ztoml_datetime_t *out);
size_t ztoml_node_len(const ZTomlDocument *doc, size_t idx);

/* Array & Table traversal */
size_t ztoml_array_at(const ZTomlDocument *doc, size_t arr_idx, size_t elem_idx);
/* Returns {NULL, 0} on NULL doc, non-table, or OOB entry_idx; ptr != NULL && len == 0 for "". */
ztoml_str_t ztoml_table_key_at(const ZTomlDocument *doc, size_t tbl_idx, size_t entry_idx);
size_t ztoml_table_val_at(const ZTomlDocument *doc, size_t tbl_idx, size_t entry_idx);
/* O(1) hash lookup on large tables; returns ZTOML_INVALID_INDEX if absent or invalid args. */
size_t ztoml_table_get(const ZTomlDocument *doc, size_t tbl_idx, const char *key, size_t key_len);

#ifdef __cplusplus
}
#endif

#endif /* ZTOML_H */

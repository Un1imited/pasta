#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef struct PastaSearch PastaSearch;
PastaSearch *pasta_search_build(const uint8_t *bytes, const size_t *ends, const uint8_t *cached, size_t count, bool background);
bool pasta_search_replace(PastaSearch *index, const size_t *rows, const uint8_t *bytes, const size_t *ends, const uint8_t *cached, size_t count);
size_t pasta_search_rows(const PastaSearch *index, const uint8_t *query, size_t length, size_t *rows);
size_t pasta_search_bits(const PastaSearch *index, const uint8_t *query, size_t length, uint64_t *words, size_t count);
void pasta_search_free(PastaSearch *index);

typedef struct PastaHistory PastaHistory;
PastaHistory *pasta_db_open(const char *path);
// Borrowed UTF-8; a null pointer means SQL NULL. Valid only during the callback.
typedef struct { const uint8_t *data; size_t length; } PastaString;
typedef struct {
    PastaString id, kind, text, source_bundle_id, ocr_text, pinyin_full, pinyin_initials;
    double date, pinned_at;
    int64_t image_byte_count;
    bool pinned, has_pinned_at, has_image_byte_count;
} PastaHistoryRow;
bool pasta_db_load(PastaHistory *db, void *context,
                   void (*receive)(void *, const PastaHistoryRow *, size_t));
void pasta_db_close(PastaHistory *db);
uint8_t *pasta_db_request(PastaHistory *db, const uint8_t *req, size_t n,
                          const uint8_t *blob, size_t m, size_t *out_len);
void pasta_db_release(uint8_t *bytes, size_t n);

typedef struct PastaHotKey PastaHotKey;
PastaHotKey *pasta_hotkey_new(void (*pressed)(void *), void *user);
int32_t pasta_hotkey_bind(PastaHotKey *key, uint32_t keycode, uint32_t modifiers);
void pasta_hotkey_drop(PastaHotKey *key);
void pasta_paste_shortcut(void);
intptr_t pasta_paste_target(intptr_t index, intptr_t count);
#include <stdbool.h>
bool pasta_login_enabled(void);
void pasta_login_set(bool enabled);
uint8_t *pasta_ocr(const void *image, size_t *len);
typedef void (*PastaCaptured)(void *context,uint32_t kind,const void *text,const void *data);
void pasta_capture(const void *board,bool ignore_remote,const void *source,const void *ignored,void *context,PastaCaptured emit);
void *pasta_to_png(const void *raw);

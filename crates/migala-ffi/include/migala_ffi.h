#ifndef MIGALA_FFI_H
#define MIGALA_FFI_H
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Open returns 0 on failure. Paths and non-null JSON are NUL-terminated UTF-8.
 * Keep the mapped dictionary inode immutable. Install updates by atomic rename. */
uint64_t migala_engine_open(const char *dict, const char *user, const char *scheme);
void migala_engine_destroy(uint64_t handle);

/* Mutations return 0 on success, -1 on failure. Query the snapshot after each
 * mutation and insert committed_text once per operation. completed_phrase is
 * the full learning record and may include text already inserted. */
int32_t migala_engine_input_key(uint64_t handle, uint32_t unicode_scalar);
int32_t migala_engine_backspace(uint64_t handle);
int32_t migala_engine_clear(uint64_t handle);
int32_t migala_engine_select_candidate(uint64_t handle, uint32_t index);
int32_t migala_engine_lock_syllable(uint64_t handle, uint32_t slot, const char *syllable);
int32_t migala_engine_pin(uint64_t handle, const char *word, const char *pinyin, bool value);
int32_t migala_engine_block(uint64_t handle, const char *word, const char *pinyin, bool value);
int32_t migala_engine_import_tsv(uint64_t handle, const char *tsv);

/* Strings are caller-owned, or NULL on failure. */
char *migala_engine_snapshot_json(uint64_t handle);
char *migala_engine_export_tsv(uint64_t handle);
void migala_string_free(char *value);

#ifdef __cplusplus
}
#endif
#endif

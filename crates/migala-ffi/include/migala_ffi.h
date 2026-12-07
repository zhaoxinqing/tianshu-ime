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
/* Input modes: 0 = T9Shuangpin, 1 = T9Quanpin, 2 = QwertyQuanpin. */
int32_t migala_engine_set_mode(uint64_t handle, int32_t mode);
int32_t migala_engine_set_fuzzy(uint64_t handle, uint32_t flags);
int32_t migala_engine_focus_slot(uint64_t handle, uint32_t slot);
int32_t migala_engine_set_context(uint64_t handle, const char *context);
/* Off by default. Opt in per current non-private editor that allows learning.
 * Set before providing editor context; invalidate after external edits. */
int32_t migala_engine_set_code_bucket_enabled(uint64_t handle, bool enabled);
int32_t migala_engine_invalidate_code_bucket_context(uint64_t handle);
int32_t migala_engine_input_key(uint64_t handle, uint32_t unicode_scalar);
int32_t migala_engine_input_key_deferred(uint64_t handle, uint32_t unicode_scalar);
int32_t migala_engine_input_pinyin(uint64_t handle, uint32_t unicode_scalar);
int32_t migala_engine_checkpoint(uint64_t handle);
int32_t migala_engine_settle(uint64_t handle, bool keep);
int32_t migala_engine_backspace(uint64_t handle);
int32_t migala_engine_clear(uint64_t handle);
int32_t migala_engine_refresh_user_dict(uint64_t handle);
int32_t migala_engine_select_candidate(uint64_t handle, uint32_t index);
int32_t migala_engine_select_candidate_deferred(uint64_t handle, uint32_t index);
/* correction is relative to the displayed default. Learn only after editor confirmation. */
int32_t migala_engine_select_candidate_deferred_with_intent(uint64_t handle, uint32_t index, bool correction);
int32_t migala_engine_learn_mandarin(uint64_t handle, const char *word, const char *pinyin, bool correction);
int32_t migala_engine_learn(uint64_t handle, const char *word, const char *pinyin);
int32_t migala_engine_lock_syllable(uint64_t handle, uint32_t slot, const char *syllable);
int32_t migala_engine_pin(uint64_t handle, const char *word, const char *pinyin, bool value);
int32_t migala_engine_block(uint64_t handle, const char *word, const char *pinyin, bool value);
int32_t migala_engine_import_tsv(uint64_t handle, const char *tsv);

/* Standalone scheme validation and user-dict backup/restore for HostApp settings. */
int32_t migala_scheme_validate(const char *scheme_json);
char *migala_userdict_backup(const char *user_path);
int32_t migala_userdict_restore(const char *user_path, const char *tsv);

/* Optional local INT8 Neural LM reranker & generative next-word predictor (shared across Android and iOS). */
uint64_t migala_reranker_open(const char *model_dir);
void migala_reranker_destroy(uint64_t handle);
int32_t migala_reranker_self_test(uint64_t handle);
char *migala_reranker_score(uint64_t handle, const char *context, const char *candidates_json);
char *migala_reranker_predict(uint64_t handle, const char *context, const char *seeds_json, uint32_t limit);

/* Strings are caller-owned, or NULL on failure. */
char *migala_engine_snapshot_json(uint64_t handle);
char *migala_engine_predict_json(uint64_t handle, const char *context, uint32_t limit);
char *migala_engine_suggest_english_json(uint64_t handle, const char *prefix, uint32_t limit);
char *migala_engine_export_tsv(uint64_t handle);
void migala_string_free(char *value);

#ifdef __cplusplus
}
#endif
#endif

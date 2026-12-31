#pragma once

#include <stdint.h>
#include <stddef.h>

#if defined(FY_ENGINE_STATIC)
#  define FY_API
#elif defined(_WIN32)
#  ifdef FY_ENGINE_BUILD
#    define FY_API __declspec(dllexport)
#  else
#    define FY_API __declspec(dllimport)
#  endif
#else
#  define FY_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct fy_engine fy_engine;
typedef struct fy_session fy_session;

typedef struct fy_candidate {
    const char *text; size_t text_len;
    const char *comment; size_t comment_len;
} fy_candidate;

typedef struct fy_snapshot {
    const char *commit; size_t commit_len;
    const char *composition; size_t composition_len;
    size_t cursor;
    const fy_candidate *candidates; size_t candidate_count;
    size_t page; size_t page_count; size_t highlighted;
    int is_last_page; int is_composing; int ascii_mode;
    size_t commit_cursor_back;
} fy_snapshot;

// Snapshot strings and candidate arrays are owned by the session and remain
// valid until the next call that mutates or snapshots that session. A commit is
// delivered by exactly one successful snapshot.

// Returns NULL when the dictionary contains no usable entries.
FY_API fy_engine *fy_engine_create(const char *dictionary_utf8, size_t length);
// Configure before creating sessions. UTF-8 directory; history is shared by
// processes using that directory. Without a path, learning is memory-only.
FY_API int fy_engine_set_user_data_path(fy_engine *engine, const char *path, size_t length);
// Configure the machine-local device shard identifier (e.g. "win-a1b2c3d4")
// used for sharded user_frequency.<device_id>.tsv writes. Must be called before
// or alongside fy_engine_set_user_data_path.
FY_API int fy_engine_set_device_id(fy_engine *engine, const char *device_id, size_t length);
// Force rescanning user frequency shards in the configured user data directory.
FY_API void fy_engine_reload_user_frequency(fy_engine *engine);
// Loads an offline zh-en TSV glossary into the engine (0 on failure, 1 on success).
FY_API int fy_engine_load_translation_glossary(fy_engine *engine,
                                             const char *tsv_utf8,
                                             size_t length);
// Looks up offline English translations for `zh_utf8` (Simplified or Traditional).
// Writes string views owned by the loaded glossary and returns the item count.
FY_API size_t fy_engine_lookup_translations(fy_engine *engine,
                                            const char *zh_utf8,
                                            size_t zh_len,
                                            const char **out_translations,
                                            size_t *out_translation_lens,
                                            const char **out_phonetics,
                                            size_t *out_phonetic_lens,
                                            size_t max_results);
FY_API void fy_engine_destroy(fy_engine *engine);
FY_API fy_session *fy_session_create(fy_engine *engine);
FY_API void fy_session_destroy(fy_session *session);
FY_API void fy_session_reset(fy_session *session);
FY_API int fy_session_process_key(fy_session *session, uint32_t key, uint32_t modifiers);
FY_API int fy_session_select_candidate(fy_session *session, size_t index);
FY_API int fy_session_page(fy_session *session, int delta);
// Tells the session that the host received text without going through it
// (keys the engine passed through), so context rules such as "3." keeping a
// half-width period still apply. An empty text clears that context.
FY_API void fy_session_note_host_text(fy_session *session, const char *text, size_t length);
// Options: "ascii_mode" (pass keys through to host), "traditional",
// "full_shape" (full-width letters, digits and symbols), "ascii_punct"
// (English instead of Chinese punctuation), "auto_pair_punct" (auto-close
// paired Chinese quotes/brackets with commit_cursor_back = 1; off by default),
// and the per-key Chinese forms "punct_bracket" ([ ] → 【】), "punct_angle"
// (< > → 《》), "punct_backslash" (\ → 、), "punct_caret" (^ → ……),
// "punct_underscore" (_ → ——), all on by default, plus "punct_yuan"
// ($ → ￥), off by default, and offline candidate gloss options
// "show_english_gloss" / "show_phonetic" (both off by default).
FY_API int fy_session_set_option(fy_session *session, const char *name, size_t name_len, int value);
FY_API int fy_session_select_schema(fy_session *session, const char *schema, size_t schema_len);
FY_API int fy_session_snapshot(fy_session *session, fy_snapshot *out);

#ifdef __cplusplus
}
#endif

#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct fy_context_model fy_context_model;

/// Loads the bundled Laya E15M ONNX model, tokenizers, vocabulary, and ONNX
/// Runtime shared library (`libonnxruntime.dylib`). Returns NULL on failure and
/// writes a diagnostic message into `err_buf`.
fy_context_model *fy_context_model_create(const char *model_dir,
                                          const char *ort_lib_path,
                                          int intra_threads,
                                          char *err_buf,
                                          size_t err_cap);

void fy_context_model_destroy(fy_context_model *model);

/// Signals any in-flight beam search (`next_words` / `compose`) on `model`
/// to abort before its next decoder step. Safe to call from any thread without
/// acquiring the inference mutex.
void fy_context_model_cancel(fy_context_model *model);

/// Scores `candidates[0..<candidate_count]` given UTF-8 preceding `context_utf8`
/// and optional typed `syllables` (e.g., "quan", "li"). Writes one raw logit per
/// candidate into `out_scores`. Returns 0 on success, non-zero on error.
int fy_context_model_choose(fy_context_model *model,
                            const char *context_utf8,
                            const char *const *syllables,
                            size_t syllable_count,
                            const char *const *candidates,
                            size_t candidate_count,
                            int traditional,
                            float *out_scores);

/// Generates next-word predictions (and optionally punctuation marks) after
/// `left_utf8` (and optional `right_utf8` after the cursor for mid-text edits).
/// Caller receives newly allocated UTF-8 strings in `out_words[0..<*out_count]`
/// and log probabilities in `out_log_probs[0..<*out_count]`, and must free the
/// strings with `fy_context_model_free_strings(out_words, *out_count)`.
int fy_context_model_next_words(fy_context_model *model,
                                const char *left_utf8,
                                const char *right_utf8,
                                int max_results,
                                int beam_size,
                                int min_chars,
                                int include_marks,
                                char **out_words,
                                float *out_log_probs,
                                size_t *out_count);

/// Composes whole sentences matching `unit_specs` (each `"f:<syllable>"` or
/// `"p:<initial>"`), re-ranked with the built-in language model (`compose_lm`).
/// Caller must free `out_sentences[0..<*out_count]` with
/// `fy_context_model_free_strings`.
int fy_context_model_compose(fy_context_model *model,
                             const char *context_utf8,
                             const char *const *unit_specs,
                             size_t unit_count,
                             int traditional,
                             int max_results,
                             int beam_size,
                             char **out_sentences,
                             float *out_scores,
                             size_t *out_count);

void fy_context_model_free_strings(char **strings, size_t count);

#ifdef __cplusplus
}
#endif

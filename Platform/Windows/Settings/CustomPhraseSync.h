#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace fengyu {

inline constexpr int64_t kCustomPhraseTombstoneRetentionSeconds = 90LL * 86400LL;

struct SyncCustomPhraseRecord {
    std::string utf8_text;
    std::string code;
    std::optional<int> weight;
    int64_t updated_at = 0;
    bool deleted = false;
};

struct SyncCustomPhraseDocument {
    std::vector<std::string> comments;
    std::vector<SyncCustomPhraseRecord> entries;
    std::vector<SyncCustomPhraseRecord> tombstones;
};

bool IsCustomWordsConflictFilename(const std::string &filename);

bool ParseCustomPhraseTsv(const std::string &contents,
                          int64_t default_timestamp,
                          bool strict,
                          SyncCustomPhraseDocument *out_document,
                          std::string *out_error_utf8 = nullptr);

SyncCustomPhraseDocument MergeCustomPhraseDocuments(
    const std::vector<SyncCustomPhraseDocument> &documents,
    int64_t now_ts);

std::string SerializeCustomPhraseSyncTsv(
    const SyncCustomPhraseDocument &document,
    int64_t default_timestamp);

}  // namespace fengyu

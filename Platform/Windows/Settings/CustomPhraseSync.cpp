#include "CustomPhraseSync.h"

#include <algorithm>
#include <cctype>
#include <charconv>
#include <unordered_map>
#include <unordered_set>

namespace fengyu {
namespace {

constexpr const char *kLegacyHeader = "# 词条<Tab>编码<Tab>可选权重";
constexpr const char *kSyncHeader = "# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除";

std::string TrimAscii(std::string value) {
    const auto not_space = [](unsigned char ch) {
        return ch != ' ' && ch != '\t' && ch != '\r' && ch != '\n';
    };
    value.erase(value.begin(), std::find_if(value.begin(), value.end(), not_space));
    value.erase(std::find_if(value.rbegin(), value.rend(), not_space).base(), value.end());
    return value;
}

std::string LowerAscii(std::string value) {
    std::transform(value.begin(), value.end(), value.begin(), [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
    });
    return value;
}

bool IsValidCode(const std::string &code) {
    if (code.empty()) return false;
    return std::all_of(code.begin(), code.end(), [](unsigned char ch) {
        return (ch >= 'a' && ch <= 'z') || ch == '\'';
    });
}

bool ParseIntField(const std::string &value, int *out) {
    const std::string trimmed = TrimAscii(value);
    if (trimmed.empty()) return false;
    int parsed = 0;
    const auto res = std::from_chars(trimmed.data(), trimmed.data() + trimmed.size(), parsed);
    if (res.ec != std::errc{} || res.ptr != trimmed.data() + trimmed.size()) return false;
    *out = parsed;
    return true;
}

bool ParseInt64Field(const std::string &value, int64_t *out) {
    const std::string trimmed = TrimAscii(value);
    if (trimmed.empty()) return false;
    int64_t parsed = 0;
    const auto res = std::from_chars(trimmed.data(), trimmed.data() + trimmed.size(), parsed);
    if (res.ec != std::errc{} || res.ptr != trimmed.data() + trimmed.size()) return false;
    *out = parsed;
    return true;
}

std::vector<std::string> SplitTabs(const std::string &line) {
    std::vector<std::string> fields;
    size_t start = 0;
    while (true) {
        const size_t tab = line.find('\t', start);
        if (tab == std::string::npos) {
            fields.push_back(line.substr(start));
            break;
        }
        fields.push_back(line.substr(start, tab - start));
        start = tab + 1;
    }
    return fields;
}

std::string RecordKey(const SyncCustomPhraseRecord &rec) {
    return rec.utf8_text + '\0' + LowerAscii(rec.code);
}

}  // namespace

bool IsCustomWordsConflictFilename(const std::string &filename) {
    if (filename == "custom_words.tsv") return false;
    const std::string suffix = ".tsv";
    if (filename.size() <= suffix.size() ||
        filename.compare(filename.size() - suffix.size(), suffix.size(), suffix) != 0) {
        return false;
    }
    return filename.rfind("custom_words ", 0) == 0 ||
           filename.rfind("custom_words-", 0) == 0 ||
           filename.rfind("custom_words.sync-conflict-", 0) == 0;
}

bool ParseCustomPhraseTsv(const std::string &contents,
                          int64_t default_timestamp,
                          bool strict,
                          SyncCustomPhraseDocument *out_document,
                          std::string *out_error_utf8) {
    if (!out_document) return false;
    *out_document = {};
    if (out_error_utf8) out_error_utf8->clear();

    size_t pos = 0;
    size_t line_number = 0;
    while (pos < contents.size()) {
        size_t end = contents.find('\n', pos);
        if (end == std::string::npos) end = contents.size();
        std::string line = contents.substr(pos, end - pos);
        pos = end + 1;
        ++line_number;

        if (line_number == 1 && line.rfind("\xEF\xBB\xBF", 0) == 0) {
            line.erase(0, 3);
        }
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const std::string trimmed = TrimAscii(line);
        if (trimmed.empty()) continue;
        if (trimmed[0] == '#' || trimmed[0] == '-') {
            if (trimmed != kLegacyHeader && trimmed != kSyncHeader) {
                out_document->comments.push_back(line);
            }
            continue;
        }

        const auto fields = SplitTabs(line);
        if (fields.size() != 2 && fields.size() != 3 && fields.size() != 5) {
            if (strict) {
                if (out_error_utf8) {
                    *out_error_utf8 = "invalid column count at line " + std::to_string(line_number);
                }
                return false;
            }
            continue;
        }

        SyncCustomPhraseRecord rec;
        rec.utf8_text = fields[0];
        rec.code = LowerAscii(TrimAscii(fields[1]));
        if (fields.size() >= 3) {
            const std::string w = TrimAscii(fields[2]);
            if (!w.empty()) {
                int parsed_weight = 0;
                if (!ParseIntField(w, &parsed_weight) || parsed_weight < 0) {
                    if (strict) {
                        if (out_error_utf8) {
                            *out_error_utf8 = "invalid weight at line " + std::to_string(line_number);
                        }
                        return false;
                    }
                    continue;
                }
                rec.weight = parsed_weight;
            }
        }
        if (fields.size() == 5) {
            int64_t ts = 0;
            if (!ParseInt64Field(fields[3], &ts) || ts < 0) {
                if (strict) {
                    if (out_error_utf8) {
                        *out_error_utf8 = "invalid timestamp at line " + std::to_string(line_number);
                    }
                    return false;
                }
                ts = default_timestamp;
            }
            const std::string del = TrimAscii(fields[4]);
            if (del != "0" && del != "1") {
                if (strict) {
                    if (out_error_utf8) {
                        *out_error_utf8 = "invalid deleted flag at line " + std::to_string(line_number);
                    }
                    return false;
                }
                rec.deleted = false;
            } else {
                rec.deleted = (del == "1");
            }
            rec.updated_at = ts;
        } else {
            rec.updated_at = default_timestamp;
            rec.deleted = false;
        }

        if (!strict) {
            if (TrimAscii(rec.utf8_text).empty() ||
                rec.utf8_text.find_first_of("\t\r\n") != std::string::npos ||
                !IsValidCode(rec.code)) {
                continue;
            }
        }

        if (rec.deleted) {
            out_document->tombstones.push_back(std::move(rec));
        } else {
            out_document->entries.push_back(std::move(rec));
        }
    }
    return true;
}

SyncCustomPhraseDocument MergeCustomPhraseDocuments(
    const std::vector<SyncCustomPhraseDocument> &documents,
    int64_t now_ts) {
    const int64_t cutoff = now_ts - kCustomPhraseTombstoneRetentionSeconds;
    SyncCustomPhraseDocument merged;
    std::unordered_set<std::string> seen_comments;
    std::unordered_map<std::string, SyncCustomPhraseRecord> by_key;
    std::vector<std::string> order;

    auto ingest = [&](SyncCustomPhraseRecord rec) {
        rec.code = LowerAscii(TrimAscii(rec.code));
        if (TrimAscii(rec.utf8_text).empty() || !IsValidCode(rec.code)) return;
        const std::string key = RecordKey(rec);
        auto it = by_key.find(key);
        if (it == by_key.end()) {
            by_key.emplace(key, std::move(rec));
            order.push_back(key);
        } else {
            const SyncCustomPhraseRecord &prev = it->second;
            if (rec.updated_at > prev.updated_at ||
                (rec.updated_at == prev.updated_at && rec.deleted && !prev.deleted)) {
                it->second = std::move(rec);
            }
        }
    };

    for (const auto &doc : documents) {
        for (const auto &comment : doc.comments) {
            if (seen_comments.insert(comment).second) {
                merged.comments.push_back(comment);
            }
        }
        for (const auto &entry : doc.entries) ingest(entry);
        for (const auto &tombstone : doc.tombstones) ingest(tombstone);
    }

    for (const auto &key : order) {
        const auto &rec = by_key.at(key);
        if (rec.deleted) {
            if (rec.updated_at >= cutoff) {
                merged.tombstones.push_back(rec);
            }
        } else {
            merged.entries.push_back(rec);
        }
    }
    return merged;
}

std::string SerializeCustomPhraseSyncTsv(
    const SyncCustomPhraseDocument &document,
    int64_t default_timestamp) {
    std::string out;
    out += kSyncHeader;
    out += '\n';
    for (const auto &comment : document.comments) {
        const std::string trimmed = TrimAscii(comment);
        if (trimmed != kLegacyHeader && trimmed != kSyncHeader) {
            out += comment;
            out += '\n';
        }
    }
    for (const auto &entry : document.entries) {
        out += entry.utf8_text;
        out += '\t';
        out += LowerAscii(entry.code);
        out += '\t';
        if (entry.weight) out += std::to_string(*entry.weight);
        out += '\t';
        out += std::to_string(entry.updated_at > 0 ? entry.updated_at : default_timestamp);
        out += "\t0\n";
    }
    for (const auto &tombstone : document.tombstones) {
        out += tombstone.utf8_text;
        out += '\t';
        out += LowerAscii(tombstone.code);
        out += "\t\t";
        out += std::to_string(tombstone.updated_at > 0 ? tombstone.updated_at : default_timestamp);
        out += "\t1\n";
    }
    return out;
}

}  // namespace fengyu

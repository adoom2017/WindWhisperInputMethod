#include "CustomPhraseStore.h"

#ifdef _WIN32
#include "CustomPhraseSync.h"
#include "SettingsStore.h"

#include <windows.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cwctype>
#include <fstream>
#include <iterator>
#include <unordered_map>
#include <unordered_set>

namespace fengyu {
namespace {

std::wstring Utf8ToWide(const std::string &value) {
    if (value.empty()) return {};
    const int length = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
        static_cast<int>(value.size()), nullptr, 0);
    if (length <= 0) return {};
    std::wstring result(static_cast<size_t>(length), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(),
                            length) != length) {
        return {};
    }
    return result;
}

std::string WideToUtf8(const std::wstring &value) {
    if (value.empty()) return {};
    const int length = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
        static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
    if (length <= 0) return {};
    std::string result(static_cast<size_t>(length), '\0');
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                            static_cast<int>(value.size()), result.data(),
                            length, nullptr, nullptr) != length) {
        return {};
    }
    return result;
}

std::wstring Trim(std::wstring value) {
    const auto not_space = [](wchar_t character) {
        return !std::iswspace(character);
    };
    value.erase(value.begin(),
                std::find_if(value.begin(), value.end(), not_space));
    value.erase(std::find_if(value.rbegin(), value.rend(), not_space).base(),
                value.end());
    return value;
}

std::string TrimAscii(std::string value) {
    const auto not_space = [](unsigned char character) {
        return character != ' ' && character != '\t' && character != '\r' &&
               character != '\n';
    };
    value.erase(value.begin(),
                std::find_if(value.begin(), value.end(), not_space));
    value.erase(std::find_if(value.rbegin(), value.rend(), not_space).base(),
                value.end());
    return value;
}

void SetError(std::wstring *error_message, const std::wstring &value) {
    if (error_message) *error_message = value;
}

int64_t CurrentUnixSeconds() {
    return static_cast<int64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count());
}

int64_t FileUnixTimestamp(const std::filesystem::path &path) {
    std::error_code error;
    const auto ftime = std::filesystem::last_write_time(path, error);
    if (error) return CurrentUnixSeconds();
    const auto sys_now = std::chrono::system_clock::now();
    const auto file_now = std::filesystem::file_time_type::clock::now();
    const auto sys_time = sys_now + std::chrono::duration_cast<std::chrono::system_clock::duration>(ftime - file_now);
    return (std::max)(int64_t{0}, static_cast<int64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        sys_time.time_since_epoch()).count()));
}

bool ReadFileBytes(const std::filesystem::path &path, std::string *out) {
    std::ifstream input(path, std::ios::binary);
    if (!input) return false;
    out->assign(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
    return true;
}

bool WriteFileAtomically(const std::filesystem::path &path,
                         const std::string &contents,
                         std::wstring *error_message) {
    std::error_code filesystem_error;
    std::filesystem::create_directories(path.parent_path(), filesystem_error);
    if (filesystem_error) {
        SetError(error_message, L"无法创建自定义词典目录。");
        return false;
    }
    std::filesystem::path temporary = path;
    temporary += L".tmp";
    std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
    if (!output) {
        SetError(error_message, L"无法写入自定义词典临时文件。");
        return false;
    }
    output.write(contents.data(), static_cast<std::streamsize>(contents.size()));
    output.close();
    if (!output) {
        std::filesystem::remove(temporary, filesystem_error);
        SetError(error_message, L"写入自定义词典失败，请检查磁盘空间。");
        return false;
    }
    if (!MoveFileExW(temporary.c_str(), path.c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        std::filesystem::remove(temporary, filesystem_error);
        SetError(error_message, L"保存失败，请确认 custom_words.tsv 未被占用。");
        return false;
    }
    return true;
}

std::vector<std::filesystem::path> SiblingConflictFiles(const std::filesystem::path &path) {
    std::vector<std::filesystem::path> out;
    if (path.filename() != L"custom_words.tsv") return out;
    std::error_code error;
    for (const auto &entry : std::filesystem::directory_iterator(path.parent_path(), error)) {
        if (error) break;
        if (!entry.is_regular_file(error)) continue;
        if (IsCustomWordsConflictFilename(entry.path().filename().u8string())) {
            out.push_back(entry.path());
        }
    }
    std::sort(out.begin(), out.end());
    return out;
}

std::string PhraseKey(const std::wstring &text, const std::string &code) {
    return WideToUtf8(text) + '\0' + code;
}

bool PopulateDocumentFromSync(const SyncCustomPhraseDocument &sync_doc,
                              int64_t now_ts,
                              CustomPhraseDocument *document,
                              std::wstring *error_message) {
    document->comments = sync_doc.comments;
    document->entries.clear();
    document->tombstones.clear();
    for (const auto &rec : sync_doc.entries) {
        CustomPhrase entry;
        entry.text = Utf8ToWide(rec.utf8_text);
        if (entry.text.empty() && !rec.utf8_text.empty()) {
            SetError(error_message, L"custom_words.tsv 包含无效的 UTF-8 文本。");
            return false;
        }
        entry.code = rec.code;
        entry.weight = rec.weight;
        entry.updated_at = rec.updated_at;
        document->entries.push_back(std::move(entry));
    }
    const int64_t cutoff = now_ts - kCustomPhraseTombstoneRetentionSeconds;
    for (const auto &rec : sync_doc.tombstones) {
        if (rec.updated_at < cutoff) continue;
        CustomPhrase tombstone;
        tombstone.text = Utf8ToWide(rec.utf8_text);
        if (tombstone.text.empty() && !rec.utf8_text.empty()) continue;
        tombstone.code = rec.code;
        tombstone.updated_at = rec.updated_at;
        document->tombstones.push_back(std::move(tombstone));
    }
    return NormalizeCustomPhrases(document, error_message);
}

}  // namespace

std::filesystem::path CustomPhraseFilePath() {
    const std::wstring dir = DataDirectory();
    if (dir.empty()) return {};
    return std::filesystem::path(dir) / L"custom_words.tsv";
}

bool NormalizeCustomPhrases(CustomPhraseDocument *document,
                            std::wstring *error_message) {
    if (!document) {
        SetError(error_message, L"自定义词组数据不可用。");
        return false;
    }
    std::unordered_map<std::string, size_t> first_index;
    for (size_t index = 0; index < document->entries.size(); ++index) {
        CustomPhrase &entry = document->entries[index];
        entry.text = Trim(std::move(entry.text));
        entry.code = TrimAscii(std::move(entry.code));
        std::transform(entry.code.begin(), entry.code.end(), entry.code.begin(),
                       [](unsigned char value) {
                           return static_cast<char>(std::tolower(value));
                       });
        const std::wstring row = std::to_wstring(index + 1);
        if (entry.text.empty()) {
            SetError(error_message, L"第 " + row + L" 个词组不能为空。");
            return false;
        }
        if (entry.text.find_first_of(L"\t\r\n") != std::wstring::npos) {
            SetError(error_message,
                     L"第 " + row + L" 个词组不能包含制表符或换行。");
            return false;
        }
        if (entry.code.empty() ||
            !std::all_of(entry.code.begin(), entry.code.end(), [](char value) {
                return (value >= 'a' && value <= 'z') || value == '\'';
            })) {
            SetError(error_message,
                     L"第 " + row + L" 个编码只能包含英文字母和撇号。");
            return false;
        }
        if (entry.weight && *entry.weight < 0) {
            SetError(error_message, L"第 " + row + L" 个权重必须是非负整数。");
            return false;
        }
        const std::string key = WideToUtf8(entry.text) + '\0' + entry.code;
        const auto inserted = first_index.emplace(key, index);
        if (!inserted.second) {
            SetError(error_message,
                     L"第 " + row + L" 个词组与第 " +
                         std::to_wstring(inserted.first->second + 1) +
                         L" 个词组重复。");
            return false;
        }
    }
    if (error_message) error_message->clear();
    return true;
}

bool LoadCustomPhrases(const std::filesystem::path &path,
                       CustomPhraseDocument *document,
                       std::wstring *error_message) {
    if (!document || path.empty()) {
        SetError(error_message, L"无法确定自定义词典路径。");
        return false;
    }
    *document = {};
    const auto conflicts = SiblingConflictFiles(path);
    const bool main_exists = std::filesystem::exists(path);
    if (!main_exists && conflicts.empty()) {
        if (error_message) error_message->clear();
        return true;
    }

    const int64_t now_ts = CurrentUnixSeconds();
    if (conflicts.empty()) {
        std::string contents;
        if (!ReadFileBytes(path, &contents)) {
            SetError(error_message, L"无法读取 custom_words.tsv。");
            return false;
        }
        SyncCustomPhraseDocument sync_doc;
        std::string utf8_err;
        if (!ParseCustomPhraseTsv(contents, FileUnixTimestamp(path), true,
                                  &sync_doc, &utf8_err)) {
            SetError(error_message, L"custom_words.tsv 格式不正确。");
            return false;
        }
        return PopulateDocumentFromSync(sync_doc, now_ts, document, error_message);
    }

    std::vector<SyncCustomPhraseDocument> docs;
    if (main_exists) {
        std::string contents;
        if (ReadFileBytes(path, &contents)) {
            SyncCustomPhraseDocument main_doc;
            if (ParseCustomPhraseTsv(contents, FileUnixTimestamp(path), false, &main_doc)) {
                docs.push_back(std::move(main_doc));
            }
        }
    }
    for (const auto &conflict : conflicts) {
        std::string contents;
        if (ReadFileBytes(conflict, &contents)) {
            SyncCustomPhraseDocument conflict_doc;
            if (ParseCustomPhraseTsv(contents, FileUnixTimestamp(conflict), false, &conflict_doc)) {
                docs.push_back(std::move(conflict_doc));
            }
        }
    }

    const SyncCustomPhraseDocument merged = MergeCustomPhraseDocuments(docs, now_ts);
    if (!PopulateDocumentFromSync(merged, now_ts, document, error_message)) {
        return false;
    }
    const std::string serialized = SerializeCustomPhraseSyncTsv(merged, now_ts);
    if (WriteFileAtomically(path, serialized, error_message)) {
        std::error_code remove_err;
        for (const auto &conflict : conflicts) {
            std::filesystem::remove(conflict, remove_err);
        }
    }
    if (error_message) error_message->clear();
    return true;
}

bool SaveCustomPhrases(const std::filesystem::path &path,
                       CustomPhraseDocument document,
                       std::wstring *error_message) {
    if (path.empty()) {
        SetError(error_message, L"无法确定自定义词典路径。");
        return false;
    }
    if (!NormalizeCustomPhrases(&document, error_message)) {
        return false;
    }

    const int64_t now_ts = CurrentUnixSeconds();
    const int64_t cutoff = now_ts - kCustomPhraseTombstoneRetentionSeconds;
    CustomPhraseDocument existing;
    std::wstring ignored_err;
    if (std::filesystem::exists(path)) {
        LoadCustomPhrases(path, &existing, &ignored_err);
    }

    std::unordered_map<std::string, CustomPhrase> existing_by_key;
    for (const auto &item : existing.entries) {
        existing_by_key[PhraseKey(item.text, item.code)] = item;
    }

    std::unordered_set<std::string> active_keys;
    SyncCustomPhraseDocument sync_doc;
    sync_doc.comments = document.comments;
    for (auto &entry : document.entries) {
        const std::string key = PhraseKey(entry.text, entry.code);
        active_keys.insert(key);
        const auto it = existing_by_key.find(key);
        if (it != existing_by_key.end() && it->second.weight == entry.weight &&
            it->second.updated_at > 0) {
            entry.updated_at = entry.updated_at > 0 ? entry.updated_at : it->second.updated_at;
        } else {
            entry.updated_at = entry.updated_at > 0 ? entry.updated_at : now_ts;
        }
        sync_doc.entries.push_back(SyncCustomPhraseRecord{
            WideToUtf8(entry.text), entry.code, entry.weight, entry.updated_at, false});
    }

    std::unordered_map<std::string, SyncCustomPhraseRecord> tombstones_by_key;
    for (const auto &t : existing.tombstones) {
        const std::string key = PhraseKey(t.text, t.code);
        if (t.updated_at >= cutoff && active_keys.find(key) == active_keys.end()) {
            tombstones_by_key[key] = SyncCustomPhraseRecord{
                WideToUtf8(t.text), t.code, std::nullopt, t.updated_at, true};
        }
    }
    for (const auto &t : document.tombstones) {
        const std::string key = PhraseKey(t.text, t.code);
        if (t.updated_at >= cutoff && active_keys.find(key) == active_keys.end()) {
            auto it = tombstones_by_key.find(key);
            if (it == tombstones_by_key.end() || t.updated_at > it->second.updated_at) {
                tombstones_by_key[key] = SyncCustomPhraseRecord{
                    WideToUtf8(t.text), t.code, std::nullopt, t.updated_at, true};
            }
        }
    }
    for (const auto &prior : existing.entries) {
        const std::string key = PhraseKey(prior.text, prior.code);
        if (active_keys.find(key) == active_keys.end()) {
            const int64_t ts = (std::max)(now_ts, prior.updated_at);
            tombstones_by_key[key] = SyncCustomPhraseRecord{
                WideToUtf8(prior.text), prior.code, std::nullopt, ts, true};
        }
    }
    for (auto &kv : tombstones_by_key) {
        sync_doc.tombstones.push_back(std::move(kv.second));
    }
    std::sort(sync_doc.tombstones.begin(), sync_doc.tombstones.end(),
              [](const SyncCustomPhraseRecord &a, const SyncCustomPhraseRecord &b) {
                  return a.code != b.code ? a.code < b.code : a.utf8_text < b.utf8_text;
              });

    const std::string serialized = SerializeCustomPhraseSyncTsv(sync_doc, now_ts);
    if (!WriteFileAtomically(path, serialized, error_message)) {
        return false;
    }
    if (error_message) error_message->clear();
    return true;
}

}  // namespace fengyu
#endif

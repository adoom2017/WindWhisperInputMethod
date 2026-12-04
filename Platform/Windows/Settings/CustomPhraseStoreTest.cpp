#include "CustomPhraseStore.h"

#include <windows.h>

#include <chrono>
#include <filesystem>
#include <fstream>

#define CHECK(condition)    \
    do {                    \
        if (!(condition)) { \
            return __LINE__; \
        }                   \
    } while (false)

int wmain() {
    wchar_t temporary_directory[MAX_PATH]{};
    CHECK(GetTempPathW(MAX_PATH, temporary_directory) > 0);
    const std::filesystem::path path =
        std::filesystem::path(temporary_directory) /
        L"windwhisper-custom-phrase-store-test.tsv";

    fengyu::CustomPhraseDocument document;
    document.comments.push_back("# preserved comment");
    document.entries.push_back({L"风语输入法", "FY", 3000000});
    document.entries.push_back({L"自定义词组", "zdycz", std::nullopt});
    std::wstring error;
    CHECK(fengyu::SaveCustomPhrases(path, document, &error));

    fengyu::CustomPhraseDocument loaded;
    CHECK(fengyu::LoadCustomPhrases(path, &loaded, &error));
    CHECK(loaded.entries.size() == 2);
    CHECK(loaded.entries[0].text == L"风语输入法");
    CHECK(loaded.entries[0].code == "fy");
    CHECK(loaded.entries[0].weight == 3000000);
    CHECK(loaded.entries[1].code == "zdycz");
    CHECK(!loaded.entries[1].weight.has_value());

    // Importing replaces the whole list with the file's entries (a file
    // exported by macOS/iOS, or saved by Notepad with a BOM and CRLF).
    const std::filesystem::path import_path =
        std::filesystem::path(temporary_directory) /
        L"windwhisper-custom-phrase-import-test.tsv";
    {
        std::ofstream file(import_path, std::ios::binary);
        file << "\xEF\xBB\xBF# \xE8\xAF\x8D\xE6\x9D\xA1<Tab>\xE7\xBC\x96\xE7\xA0\x81<Tab>\xE5\x8F\xAF\xE9\x80\x89\xE6\x9D\x83\xE9\x87\x8D\r\n"
             << "\xE5\xAF\xBC\xE5\x85\xA5\xE8\xAF\x8D\xE7\xBB\x84\tdrcz\t4000000\r\n";
    }
    CHECK(fengyu::LoadCustomPhrases(import_path, &loaded, &error));
    CHECK(loaded.entries.size() == 1);
    CHECK(loaded.entries[0].text == L"导入词组");
    CHECK(loaded.entries[0].weight == 4000000);

    // The same phrase and code (codes compare lowercased) is a duplicate.
    loaded.entries.push_back({L"导入词组", "DRCZ", std::nullopt});
    CHECK(!fengyu::NormalizeCustomPhrases(&loaded, &error));
    CHECK(!error.empty());

    // Saving with an entry removed emits a tombstone; conflict-copy absorption
    // respects LWW (newer tombstone deletes older add).
    const std::filesystem::path sync_dir =
        std::filesystem::path(temporary_directory) / L"windwhisper-custom-phrase-sync-dir";
    std::error_code remove_error;
    std::filesystem::remove_all(sync_dir, remove_error);
    std::filesystem::create_directories(sync_dir, remove_error);
    const std::filesystem::path main_sync = sync_dir / L"custom_words.tsv";
    const int64_t now_ts = static_cast<int64_t>(
        std::chrono::duration_cast<std::chrono::seconds>(
            std::chrono::system_clock::now().time_since_epoch())
            .count());
    const int64_t older_ts = now_ts - 600;
    const int64_t newer_ts = now_ts - 60;
    fengyu::CustomPhraseDocument sync_doc;
    sync_doc.entries.push_back({L"保留词", "blc", std::nullopt, older_ts});
    sync_doc.entries.push_back({L"待删词", "dsc", std::nullopt, older_ts});
    CHECK(fengyu::SaveCustomPhrases(main_sync, sync_doc, &error));

    {
        std::ofstream conflict(sync_dir / L"custom_words 2.tsv", std::ios::binary);
        conflict << "\xE5\xBE\x85\xE5\x88\xA0\xE8\xAF\x8D\tdsc\t\t" << newer_ts << "\t1\n";
    }
    fengyu::CustomPhraseDocument reconciled;
    CHECK(fengyu::LoadCustomPhrases(main_sync, &reconciled, &error));
    CHECK(reconciled.entries.size() == 1);
    CHECK(reconciled.entries[0].text == L"保留词");
    CHECK(reconciled.tombstones.size() == 1);
    CHECK(reconciled.tombstones[0].text == L"待删词");
    CHECK(!std::filesystem::exists(sync_dir / L"custom_words 2.tsv"));

    std::filesystem::remove_all(sync_dir, remove_error);
    std::filesystem::remove(path, remove_error);
    std::filesystem::remove(import_path, remove_error);
    return 0;
}

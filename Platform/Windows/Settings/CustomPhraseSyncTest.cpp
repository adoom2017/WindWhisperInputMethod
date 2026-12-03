#include "CustomPhraseSync.h"

#include <iostream>
#include <stdexcept>

#define CHECK(cond)                                                            \
    do {                                                                       \
        if (!(cond)) throw std::runtime_error("Check failed at line " + std::to_string(__LINE__)); \
    } while (false)

int main() {
    using namespace fengyu;

    CHECK(IsCustomWordsConflictFilename("custom_words 2.tsv"));
    CHECK(IsCustomWordsConflictFilename("custom_words.sync-conflict-20261203.tsv"));
    CHECK(IsCustomWordsConflictFilename("custom_words-PC1.tsv"));
    CHECK(!IsCustomWordsConflictFilename("custom_words.tsv"));
    CHECK(!IsCustomWordsConflictFilename("custom_words.tsv.tmp"));

    // 1. Backward compatibility with 2-col and 3-col TSV + UTF-8 BOM.
    SyncCustomPhraseDocument legacy_doc;
    const std::string legacy_tsv =
        "\xEF\xBB\xBF# preserved comment\r\n"
        "风语\tfy\r\n"
        "输入法\tsrf\t4000000\r\n";
    CHECK(ParseCustomPhraseTsv(legacy_tsv, 1000, true, &legacy_doc));
    CHECK(legacy_doc.comments.size() == 1);
    CHECK(legacy_doc.entries.size() == 2);
    CHECK(legacy_doc.entries[0].updated_at == 1000 && !legacy_doc.entries[0].deleted);
    CHECK(legacy_doc.entries[1].weight == 4000000);

    // 2. LWW merge: newer tombstone overrides older add; newer add overrides older tombstone.
    SyncCustomPhraseDocument doc_a;
    CHECK(ParseCustomPhraseTsv(
        "旧词\tjc\t\t1000\t0\n"
        "复活词\tfhc\t\t2000\t0\n"
        "过期墓碑\tgqmb\t\t100\t1\n",
        1000, true, &doc_a));

    SyncCustomPhraseDocument doc_b;
    CHECK(ParseCustomPhraseTsv(
        "旧词\tjc\t\t1500\t1\n"
        "复活词\tfhc\t\t1200\t1\n"
        "新词\txc\t3500000\t1800\t0\n",
        1500, true, &doc_b));

    const int64_t now_ts = 100 + kCustomPhraseTombstoneRetentionSeconds + 10;
    const SyncCustomPhraseDocument merged = MergeCustomPhraseDocuments({doc_a, doc_b}, now_ts);
    CHECK(merged.entries.size() == 2);
    CHECK(merged.entries[0].utf8_text == "复活词");
    CHECK(merged.entries[1].utf8_text == "新词");
    CHECK(merged.entries[1].weight == 3500000);
    // "旧词" tombstone is retained (updated_at=1500 >= cutoff), "过期墓碑" (100) is pruned.
    CHECK(merged.tombstones.size() == 1);
    CHECK(merged.tombstones[0].utf8_text == "旧词");

    const std::string serialized = SerializeCustomPhraseSyncTsv(merged, now_ts);
    SyncCustomPhraseDocument roundtrip;
    CHECK(ParseCustomPhraseTsv(serialized, now_ts, true, &roundtrip));
    CHECK(roundtrip.entries.size() == 2);
    CHECK(roundtrip.tombstones.size() == 1);
    CHECK(roundtrip.tombstones[0].utf8_text == "旧词");

    std::cout << "CustomPhraseSyncTest passed\n";
    return 0;
}

#pragma once

#include <algorithm>
#include <cstddef>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace windwhisper {

struct TranslationGlossItem {
    std::string english;
    std::string phonetic;
};

struct TranslationGlossEntry {
    std::string zh;
    std::string first_plain;
    std::string first_with_phonetic;
    std::vector<TranslationGlossItem> items;
};

class TranslationGlossary {
public:
    bool Load(std::string_view tsv_utf8) {
        std::vector<TranslationGlossEntry> parsed;
        size_t pos = 0;
        while (pos < tsv_utf8.size()) {
            size_t end = tsv_utf8.find('\n', pos);
            if (end == std::string_view::npos) end = tsv_utf8.size();
            std::string_view line = tsv_utf8.substr(pos, end - pos);
            pos = end + 1;
            if (!line.empty() && line.back() == '\r') {
                line.remove_suffix(1);
            }
            if (line.empty() || line[0] == '#') continue;

            const size_t tab1 = line.find('\t');
            if (tab1 == std::string_view::npos || tab1 == 0) continue;
            const size_t tab2 = line.find('\t', tab1 + 1);
            const std::string_view zh = line.substr(0, tab1);
            const std::string_view ens = (tab2 == std::string_view::npos)
                                             ? line.substr(tab1 + 1)
                                             : line.substr(tab1 + 1, tab2 - tab1 - 1);
            const std::string_view ipas = (tab2 == std::string_view::npos)
                                              ? std::string_view{}
                                              : line.substr(tab2 + 1);
            if (ens.empty()) continue;

            TranslationGlossEntry entry;
            entry.zh = std::string(zh);
            SplitPipeItems(ens, ipas, entry.items);
            if (entry.items.empty()) continue;

            entry.first_plain = entry.items.front().english;
            if (!entry.items.front().phonetic.empty()) {
                entry.first_with_phonetic =
                    entry.items.front().english + " /" + entry.items.front().phonetic + "/";
            } else {
                entry.first_with_phonetic = entry.first_plain;
            }
            parsed.push_back(std::move(entry));
        }

        if (parsed.empty()) return false;
        std::sort(parsed.begin(), parsed.end(),
                  [](const TranslationGlossEntry &a, const TranslationGlossEntry &b) {
                      return a.zh < b.zh;
                  });
        // Keep the first row on any duplicate headword.
        parsed.erase(std::unique(parsed.begin(), parsed.end(),
                                 [](const TranslationGlossEntry &a, const TranslationGlossEntry &b) {
                                     return a.zh == b.zh;
                                 }),
                     parsed.end());
        entries_ = std::move(parsed);
        return true;
    }

    bool Empty() const { return entries_.empty(); }
    size_t Size() const { return entries_.size(); }

    const TranslationGlossEntry *Find(std::string_view zh) const {
        if (entries_.empty() || zh.empty()) return nullptr;
        auto it = std::lower_bound(
            entries_.begin(), entries_.end(), zh,
            [](const TranslationGlossEntry &entry, std::string_view target) {
                return entry.zh < target;
            });
        if (it != entries_.end() && it->zh == zh) {
            return &(*it);
        }
        return nullptr;
    }

    const std::string &FirstGloss(std::string_view zh, bool include_phonetic) const {
        static const std::string kEmpty;
        const TranslationGlossEntry *entry = Find(zh);
        if (!entry) return kEmpty;
        return include_phonetic ? entry->first_with_phonetic : entry->first_plain;
    }

private:
    std::vector<TranslationGlossEntry> entries_;

    static void SplitPipeItems(std::string_view ens,
                               std::string_view ipas,
                               std::vector<TranslationGlossItem> &out) {
        size_t ep = 0;
        size_t ip = 0;
        while (ep <= ens.size()) {
            const size_t en_sep = ens.find('|', ep);
            const std::string_view en =
                (en_sep == std::string_view::npos) ? ens.substr(ep) : ens.substr(ep, en_sep - ep);
            std::string_view ipa;
            if (ip <= ipas.size() && !ipas.empty()) {
                const size_t ipa_sep = ipas.find('|', ip);
                ipa = (ipa_sep == std::string_view::npos) ? ipas.substr(ip)
                                                          : ipas.substr(ip, ipa_sep - ip);
                ip = (ipa_sep == std::string_view::npos) ? ipas.size() + 1 : ipa_sep + 1;
            }
            if (!en.empty()) {
                out.push_back({std::string(en), std::string(ipa)});
            }
            if (en_sep == std::string_view::npos) break;
            ep = en_sep + 1;
        }
    }
};

}  // namespace windwhisper

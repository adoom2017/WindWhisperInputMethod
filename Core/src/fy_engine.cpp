#include "fy_engine.h"
#include "dynamic_commands.h"
#include "translation_glossary.h"
#include "user_frequency.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <cctype>
#include <unordered_map>
#include <string>
#include <vector>

namespace {
constexpr size_t kPageSize = 5;
constexpr uint32_t kKeyBackspace = 0xFF08;
constexpr uint32_t kKeyReturn = 0xFF0D;
constexpr uint32_t kKeyEscape = 0xFF1B;
constexpr uint32_t kKeyPageUp = 0xFF55;
constexpr uint32_t kKeyPageDown = 0xFF56;
constexpr uint32_t kKeyLeft = 0xFF51;
constexpr uint32_t kKeyUp = 0xFF52;
constexpr uint32_t kKeyRight = 0xFF53;
constexpr uint32_t kKeyDown = 0xFF54;
constexpr uint32_t kModifierControl = 1u << 2;
constexpr uint32_t kModifierOption = 1u << 3;

struct Entry {
    enum class Kind { Shape, Pinyin, Phonetic };
    std::string text;
    std::string code;
    std::string comment;
    int weight = 0;
    int order = 0;
    Kind kind = Kind::Pinyin;
    std::string source_text;
    // User phrases are committed exactly as written, without script conversion.
    bool custom = false;
};

std::string lower_ascii(std::string text) {
    for (char &character : text) {
        if (character >= 'A' && character <= 'Z') {
            character += 'a' - 'A';
        }
    }
    return text;
}
}

struct fy_engine {
    UserFrequency user_frequency;
    windwhisper::TranslationGlossary translation_glossary;
    std::vector<Entry> entries;
    std::unordered_map<std::string, std::vector<size_t>> exact[3];
    std::vector<size_t> prefix_order[3];
    std::unordered_map<std::string, float> bigram;
    std::unordered_map<std::string, float> trigram;
    double log_corpus_scale = 14.0;
};

struct fy_session {
    fy_engine *engine = nullptr;
    std::string code;
    std::string commit;
    std::string exported_commit;
    size_t commit_cursor_back = 0;
    std::string schema = "fullPinyin";
    bool ascii_mode = false;
    bool traditional = false;
    bool full_shape = false;
    bool ascii_punct = false;
    bool auto_pair_punct = false;
    // Per-key Chinese forms; each can be turned off to keep the ASCII key.
    bool punct_bracket = true;
    bool punct_angle = true;
    bool punct_backslash = true;
    bool punct_caret = true;
    bool punct_underscore = true;
    bool punct_yuan = false;
    bool show_english_gloss = false;
    bool show_phonetic = false;
    bool double_quote_open = false;
    bool single_quote_open = false;
    // Last ASCII key that reached the host literally; keeps "3." and "12:30"
    // half-width after a digit.
    uint32_t previous_literal = 0;
    size_t page = 0;
    size_t highlighted = 0;
    std::vector<Entry> matches;
    std::vector<fy_candidate> exported;
    std::vector<std::string> exported_comments;
};

namespace {
std::string full_width_character(uint32_t key) {
    if (key == ' ') return "\xE3\x80\x80";
    const uint32_t scalar = key + 0xFEE0;
    std::string result;
    result.push_back(static_cast<char>(0xE0 | (scalar >> 12)));
    result.push_back(static_cast<char>(0x80 | ((scalar >> 6) & 0x3F)));
    result.push_back(static_cast<char>(0x80 | (scalar & 0x3F)));
    return result;
}

struct PunctuationResult {
    std::string text;
    size_t cursor_back = 0;
};

// Chinese punctuation for writing; functional symbols such as `@ # % / $`
// stay ASCII unless full-width characters are enabled. Empty text means the
// key should reach the host unchanged.
PunctuationResult punctuation_result(fy_session *session, uint32_t key, uint32_t previous) {
    if (key < 0x20 || key > 0x7E) return {};
    if (!session->ascii_punct) {
        if (!session->full_shape && previous >= '0' && previous <= '9' &&
            (key == '.' || key == ':')) {
            return {std::string(1, static_cast<char>(key)), 0};
        }
        switch (key) {
        case ',': return {"，", 0};
        case '.': return {"。", 0};
        case '?': return {"？", 0};
        case '!': return {"！", 0};
        case ':': return {"：", 0};
        case ';': return {"；", 0};
        case '(':
            if (session->auto_pair_punct) return {"（）", 1};
            return {"（", 0};
        case ')': return {"）", 0};
        case '[':
            if (session->punct_bracket) {
                return session->auto_pair_punct
                           ? PunctuationResult{"【】", 1}
                           : PunctuationResult{"【", 0};
            }
            break;
        case ']': if (session->punct_bracket) return {"】", 0}; break;
        case '<':
            if (session->punct_angle) {
                return session->auto_pair_punct
                           ? PunctuationResult{"《》", 1}
                           : PunctuationResult{"《", 0};
            }
            break;
        case '>': if (session->punct_angle) return {"》", 0}; break;
        case '\\': if (session->punct_backslash) return {"、", 0}; break;
        case '^': if (session->punct_caret) return {"……", 0}; break;
        case '_': if (session->punct_underscore) return {"——", 0}; break;
        case '$': if (session->punct_yuan) return {"￥", 0}; break;
        case '"':
            if (session->auto_pair_punct) {
                session->double_quote_open = false;
                return {"“”", 1};
            }
            session->double_quote_open = !session->double_quote_open;
            return {session->double_quote_open ? "“" : "”", 0};
        case '\'':
            if (session->auto_pair_punct) {
                session->single_quote_open = false;
                return {"‘’", 1};
            }
            session->single_quote_open = !session->single_quote_open;
            return {session->single_quote_open ? "‘" : "’", 0};
        default:
            break;
        }
    }
    if (!session->full_shape) return {};
    return {full_width_character(key), 0};
}

size_t kind_index(Entry::Kind kind) {
    return kind == Entry::Kind::Shape ? 0 : kind == Entry::Kind::Pinyin ? 1 : 2;
}

void rebuild_indexes(fy_engine *engine) {
    for (size_t kind = 0; kind < 3; ++kind) {
        engine->exact[kind].clear();
        engine->prefix_order[kind].clear();
    }
    int max_weight = 0;
    for (size_t i = 0; i < engine->entries.size(); ++i) {
        const size_t kind = kind_index(engine->entries[i].kind);
        engine->exact[kind][engine->entries[i].code].push_back(i);
        engine->prefix_order[kind].push_back(i);
        if (engine->entries[i].kind != Entry::Kind::Shape) {
            max_weight = std::max(max_weight, engine->entries[i].weight);
        }
    }
    engine->log_corpus_scale =
        std::max(14.0, std::log1p(static_cast<double>(std::max(max_weight, 0))) + 2.5);
    for (size_t kind = 0; kind < 3; ++kind) {
        for (auto &kv : engine->exact[kind]) {
            std::stable_sort(kv.second.begin(), kv.second.end(),
                             [&](size_t lhs, size_t rhs) {
                                 const Entry &a = engine->entries[lhs];
                                 const Entry &b = engine->entries[rhs];
                                 if (a.weight != b.weight) return a.weight > b.weight;
                                 return a.order < b.order;
                             });
        }
    }
    for (auto &index : engine->prefix_order) {
        std::sort(index.begin(), index.end(), [&](size_t lhs, size_t rhs) {
            const Entry &a = engine->entries[lhs];
            const Entry &b = engine->entries[rhs];
            if (a.code != b.code) return a.code < b.code;
            if (a.weight != b.weight) return a.weight > b.weight;
            return a.order < b.order;
        });
    }
}

std::vector<std::string> utf8_chars(const std::string &text);

void observe_language_model(fy_engine *engine, const std::string &text, int frequency) {
    if (frequency <= 0) return;
    const auto chars = utf8_chars(text);
    if (chars.size() < 2 || chars.size() > 12) return;
    const float contribution = std::log1p(static_cast<float>(frequency));
    for (size_t i = 1; i < chars.size(); ++i) {
        engine->bigram[chars[i - 1] + chars[i]] += contribution;
    }
    for (size_t i = 2; i < chars.size(); ++i) {
        engine->trigram[chars[i - 2] + chars[i - 1] + chars[i]] += contribution;
    }
}

double language_model_score(const fy_engine *engine, const std::string &text) {
    const auto chars = utf8_chars(text);
    if (chars.size() < 2) return 0.0;
    double bigram = 0.0;
    for (size_t i = 1; i < chars.size(); ++i) {
        bigram += std::log1p(engine->bigram.count(chars[i - 1] + chars[i])
                                 ? engine->bigram.at(chars[i - 1] + chars[i])
                                 : 0.0f);
    }
    bigram /= static_cast<double>(chars.size() - 1);
    if (chars.size() < 3) return bigram;
    double trigram = 0.0;
    for (size_t i = 2; i < chars.size(); ++i) {
        const std::string key = chars[i - 2] + chars[i - 1] + chars[i];
        trigram += std::log1p(engine->trigram.count(key) ? engine->trigram.at(key) : 0.0f);
    }
    trigram /= static_cast<double>(chars.size() - 2);
    return bigram * 0.8 + trigram * 1.2;
}

std::string flypy_syllable(std::string value) {
    value = lower_ascii(std::move(value));
    std::string normalized;
    normalized.reserve(value.size());
    for (char c : value) {
        normalized.push_back(c == 'v' ? 'v' : c);
    }
    static const std::unordered_map<std::string, std::string> zero = {
        {"a", "aa"}, {"ai", "ai"}, {"an", "an"}, {"ang", "ah"},
        {"ao", "ao"}, {"e", "ee"}, {"ei", "ei"}, {"en", "en"},
        {"eng", "eg"}, {"er", "er"}, {"o", "oo"}, {"ou", "ou"}};
    if (const auto it = zero.find(normalized); it != zero.end()) {
        return it->second;
    }
    std::string initial;
    std::string final;
    if (normalized.rfind("zh", 0) == 0 || normalized.rfind("ch", 0) == 0 ||
        normalized.rfind("sh", 0) == 0) {
        initial = normalized.substr(0, 2);
        final = normalized.substr(2);
    } else if (!normalized.empty()) {
        initial = normalized.substr(0, 1);
        final = normalized.substr(1);
    } else {
        return {};
    }
    static const std::unordered_map<std::string, std::string> initials = {
        {"zh", "v"}, {"ch", "i"}, {"sh", "u"}};
    static const std::unordered_map<std::string, std::string> finals = {
        {"a", "a"}, {"o", "o"}, {"e", "e"}, {"i", "i"}, {"u", "u"},
        {"v", "v"}, {"iu", "q"}, {"ei", "w"}, {"uan", "r"},
        {"ue", "t"}, {"ve", "t"}, {"un", "y"}, {"uo", "o"},
        {"ie", "p"}, {"iong", "s"}, {"ong", "s"}, {"ing", "k"},
        {"uai", "k"}, {"ai", "d"}, {"en", "f"}, {"eng", "g"},
        {"iang", "l"}, {"uang", "l"}, {"ang", "h"}, {"ian", "m"},
        {"an", "j"}, {"ou", "z"}, {"ua", "x"}, {"ia", "x"},
        {"iao", "n"}, {"ao", "c"}, {"ui", "v"}, {"in", "b"}};
    const auto final_it = finals.find(final);
    if (final_it == finals.end()) {
        return {};
    }
    const auto initial_it = initials.find(initial);
    return (initial_it == initials.end() ? initial : initial_it->second) +
           final_it->second;
}

std::vector<std::string> utf8_chars(const std::string &text) {
    std::vector<std::string> result;
    for (size_t i = 0; i < text.size();) {
        const unsigned char lead = static_cast<unsigned char>(text[i]);
        size_t width = lead < 0x80 ? 1 : (lead < 0xE0 ? 2 : (lead < 0xF0 ? 3 : 4));
        if (i + width > text.size()) width = 1;
        result.push_back(text.substr(i, width));
        i += width;
    }
    return result;
}

std::string simplify_text(const std::string &text) {
    // The consolidated file keeps essay rows in traditional form.  Keep the
    // conversion dependency-free on Windows; this table covers the common
    // variants used by the bundled corpus and the validation fixtures.
    static const std::unordered_map<std::string, std::string> map = {
        {"氣", "气"}, {"還", "还"}, {"樣", "样"}, {"們", "们"},
        {"這", "这"}, {"個", "个"}, {"時", "时"}, {"間", "间"},
        {"國", "国"}, {"學", "学"}, {"習", "习"}, {"漢", "汉"},
        {"風", "风"}, {"語", "语"}, {"輸", "输"}, {"嗎", "吗"},
        {"麼", "么"}, {"無", "无"}, {"與", "与"}, {"為", "为"},
        {"來", "来"}, {"發", "发"}, {"長", "长"}, {"開", "开"},
        {"關", "关"}, {"門", "门"}, {"點", "点"}, {"電", "电"},
        {"腦", "脑"}, {"話", "话"}, {"說", "说"}, {"現", "现"},
        {"純", "纯"}, {"趨", "趋"}, {"預", "预"}, {"報", "报"},
        {"圖", "图"}, {"勢", "势"}, {"對", "对"}, {"應", "应"},
        {"該", "该"}, {"從", "从"}, {"進", "进"}, {"過", "过"},
        {"後", "后"}, {"裡", "里"}};
    std::string result;
    for (const auto &character : utf8_chars(text)) {
        const auto it = map.find(character);
        result += it == map.end() ? character : it->second;
    }
    return result;
}

std::string traditionalize_text(const std::string &text) {
    static const std::unordered_map<std::string, std::string> map = {
        {"汉", "漢"}, {"还", "還"}, {"样", "樣"}, {"们", "們"},
        {"这", "這"}, {"个", "個"}, {"时", "時"}, {"间", "間"},
        {"国", "國"}, {"学", "學"}, {"习", "習"}, {"风", "風"},
        {"语", "語"}, {"输", "輸"}, {"入", "入"}, {"发", "發"},
        {"长", "長"}, {"开", "開"}, {"关", "關"}, {"门", "門"},
        {"点", "點"}, {"电", "電"}, {"脑", "腦"}, {"话", "話"},
        {"说", "說"}, {"现", "現"}, {"纯", "純"}, {"气", "氣"},
        {"预", "預"}, {"报", "報"}, {"图", "圖"}, {"势", "勢"},
        {"来", "來"}, {"对", "對"}, {"应", "應"}, {"该", "該"},
        {"从", "從"}, {"进", "進"}, {"过", "過"}, {"后", "後"},
        {"里", "裡"}, {"与", "與"}, {"为", "為"}, {"吗", "嗎"},
        {"么", "麼"}, {"无", "無"}};
    std::string result;
    for (const auto &character : utf8_chars(text)) {
        const auto it = map.find(character);
        result += it == map.end() ? character : it->second;
    }
    return result;
}

void add_entry(fy_engine *engine, std::string text, std::string code,
               int weight, int order, Entry::Kind kind, bool custom = false) {
    if (text.empty() || code.empty()) return;
    engine->entries.push_back({std::move(text), lower_ascii(std::move(code)), {},
                               weight, order, kind, {}, custom});
}

std::string display_text(const Entry &entry, bool traditional) {
    if (entry.custom) return entry.source_text;
    return traditional ? traditionalize_text(entry.source_text)
                       : simplify_text(entry.source_text);
}

struct SentencePath {
    std::string text;
    double score = 0;
    int segments = 0;
};

struct SentenceMatches {
    std::vector<Entry> complete;
    std::vector<Entry> partial;
};

SentenceMatches sentence_matches(const fy_session *session,
                                 const std::string &needle,
                                 Entry::Kind kind) {
    SentenceMatches output;
    if (needle.empty()) return output;

    const auto &index = session->engine->exact[kind_index(kind)];
    const double scale = session->engine->log_corpus_scale;
    std::vector<std::vector<SentencePath>> paths(needle.size() + 1);
    paths[0].push_back({});

    auto rank_and_dedup = [&](std::vector<SentencePath> &list, size_t limit) {
        std::vector<std::pair<size_t, double>> scored;
        scored.reserve(list.size());
        for (size_t i = 0; i < list.size(); ++i) {
            const double total = list[i].score +
                                 language_model_score(session->engine, list[i].text) * 1.5;
            scored.emplace_back(i, total);
        }
        std::stable_sort(scored.begin(), scored.end(),
                         [&](const auto &a, const auto &b) {
                             if (a.second != b.second) return a.second > b.second;
                             return list[a.first].text < list[b.first].text;
                         });
        std::vector<SentencePath> kept;
        kept.reserve(std::min(limit, scored.size()));
        std::unordered_map<std::string, bool> seen;
        for (const auto &item : scored) {
            const SentencePath &candidate = list[item.first];
            if (!seen.emplace(candidate.text, true).second) continue;
            kept.push_back(candidate);
            if (kept.size() >= limit) break;
        }
        list = std::move(kept);
    };

    for (size_t position = 0; position < needle.size(); ++position) {
        if (paths[position].empty()) continue;
        const size_t upper = std::min(needle.size(), position + 24);
        for (size_t end = position + 1; end <= upper; ++end) {
            if (kind == Entry::Kind::Phonetic && ((end - position) & 1u)) continue;
            const auto found = index.find(needle.substr(position, end - position));
            if (found == index.end()) continue;
            const size_t limit = std::min<size_t>(found->second.size(), 8);
            for (const SentencePath &path : paths[position]) {
                for (size_t i = 0; i < limit; ++i) {
                    const Entry &entry = session->engine->entries[found->second[i]];
                    const double token_log_prob =
                        std::log1p(static_cast<double>(std::max(entry.weight, 0))) - scale;
                    paths[end].push_back({path.text + entry.text,
                                          path.score + token_log_prob,
                                          path.segments + 1});
                }
            }
            if (paths[end].size() > 32) {
                rank_and_dedup(paths[end], 24);
            }
        }
    }

    if (!paths[needle.size()].empty()) {
        rank_and_dedup(paths[needle.size()], 20);
        for (const SentencePath &path : paths[needle.size()]) {
            output.complete.push_back({path.text, needle, {},
                                       static_cast<int>(path.score * 1000.0),
                                       static_cast<int>(output.complete.size()), kind, {}, false});
        }
        return output;
    }

    for (size_t best_end = needle.size(); best_end > 1;) {
        --best_end;
        if (paths[best_end].empty()) continue;
        rank_and_dedup(paths[best_end], 8);
        const std::string tail = needle.substr(best_end);
        for (const SentencePath &path : paths[best_end]) {
            output.partial.push_back({path.text + tail, needle, {},
                                      static_cast<int>(path.score * 1000.0),
                                      static_cast<int>(output.partial.size()), kind, {}, false});
        }
        break;
    }
    return output;
}

void refresh(fy_session *session) {
    session->matches.clear();
    session->page = 0;
    session->highlighted = 0;
    const std::string raw_needle = lower_ascii(session->code);
    if (raw_needle.empty()) {
        return;
    }
    if (session->code[0] == '=') {
        if (session->code.size() == 1) {
            Entry entry;
            entry.text = session->full_shape ? full_width_character('=') : "=";
            entry.comment = "计算器 例: =1024*16";
            entry.source_text = entry.text;
            session->matches.push_back(std::move(entry));
        } else {
            for (const auto &item :
                 windwhisper::EvaluateCalculatorExpression(session->code.substr(1))) {
                Entry entry;
                entry.text = item.text;
                entry.comment = item.comment;
                entry.source_text = item.text;
                session->matches.push_back(std::move(entry));
            }
        }
        return;
    }
    if (session->code[0] == ';') {
        for (const auto &item : windwhisper::EvaluatePrefixCommand(
                 session->code.substr(1), session->ascii_punct,
                 session->full_shape)) {
            Entry entry;
            entry.text = item.text;
            entry.comment = item.comment;
            entry.source_text = item.text;
            session->matches.push_back(std::move(entry));
        }
        return;
    }
    const size_t marker = raw_needle.find('~');
    std::string needle = marker == std::string::npos
                             ? raw_needle
                             : raw_needle.substr(0, marker);
    const std::string auxiliary = marker == std::string::npos
                                      ? std::string()
                                      : raw_needle.substr(marker + 1);
    const bool shape = session->schema == "flypy" || session->schema == "flypyShape";
    const bool phonetic = session->schema == "flypyPhonetic";
    if (!shape && !phonetic) {
        std::string stripped;
        stripped.reserve(needle.size());
        for (char c : needle) {
            if (c != '\'') stripped.push_back(c);
        }
        needle = std::move(stripped);
        if (needle.empty()) return;
    }

    auto collect_into = [&](Entry::Kind kind, std::vector<Entry> &dest) {
        const auto &entries = session->engine->entries;
        const auto &index = session->engine->prefix_order[kind_index(kind)];
        auto current = std::lower_bound(
            index.begin(), index.end(), needle,
            [&](size_t id, const std::string &value) {
                return entries[id].code < value;
            });
        for (; current != index.end(); ++current) {
            const Entry &entry = entries[*current];
            if (entry.code.rfind(needle, 0) != 0) {
                break;
            }
            if (marker != std::string::npos) {
                const std::string suffix = entry.code.substr(needle.size());
                if (suffix.rfind(auxiliary, 0) != 0) continue;
            }
            dest.push_back(entry);
        }
    };

    if (marker != std::string::npos || shape) {
        collect_into(Entry::Kind::Shape, session->matches);
        if (marker == std::string::npos && session->matches.empty()) {
            collect_into(Entry::Kind::Pinyin, session->matches);
        }
        const auto frequencies = session->engine->user_frequency.frequencies(
            "flypyShape", raw_needle);
        std::stable_sort(
            session->matches.begin(), session->matches.end(),
            [&](const Entry &lhs, const Entry &rhs) {
                const auto lhs_frequency = frequencies.find(lhs.text);
                const auto rhs_frequency = frequencies.find(rhs.text);
                const double lhs_score = lhs_frequency == frequencies.end() ? 0.0 : lhs_frequency->second;
                const double rhs_score = rhs_frequency == frequencies.end() ? 0.0 : rhs_frequency->second;
                if (std::fabs(lhs_score - rhs_score) > 1e-9) return lhs_score > rhs_score;
                const bool lhs_exact = marker == std::string::npos && lhs.code == needle;
                const bool rhs_exact = marker == std::string::npos && rhs.code == needle;
                return lhs_exact != rhs_exact ? lhs_exact > rhs_exact
                                              : lhs.weight != rhs.weight
                                                    ? lhs.weight > rhs.weight
                                                    : lhs.order < rhs.order;
            });
    } else {
        const Entry::Kind kind = phonetic ? Entry::Kind::Phonetic : Entry::Kind::Pinyin;
        const auto &entries = session->engine->entries;
        const auto &index = session->engine->prefix_order[kind_index(kind)];
        auto current = std::lower_bound(
            index.begin(), index.end(), needle,
            [&](size_t id, const std::string &value) {
                return entries[id].code < value;
            });
        std::vector<size_t> exact_ids;
        std::vector<size_t> prefix_ids;
        for (; current != index.end(); ++current) {
            const size_t id = *current;
            const Entry &entry = entries[id];
            if (entry.code.rfind(needle, 0) != 0) break;
            if (entry.code == needle) {
                exact_ids.push_back(id);
            } else {
                prefix_ids.push_back(id);
            }
        }
        auto by_weight_id = [&](size_t lhs, size_t rhs) {
            if (entries[lhs].weight != entries[rhs].weight) {
                return entries[lhs].weight > entries[rhs].weight;
            }
            return entries[lhs].order < entries[rhs].order;
        };
        std::stable_sort(exact_ids.begin(), exact_ids.end(), by_weight_id);
        constexpr size_t kMaxPrefixCollected = 500;
        if (prefix_ids.size() > kMaxPrefixCollected) {
            std::partial_sort(prefix_ids.begin(),
                              prefix_ids.begin() + static_cast<std::ptrdiff_t>(kMaxPrefixCollected),
                              prefix_ids.end(), by_weight_id);
            prefix_ids.resize(kMaxPrefixCollected);
        } else {
            std::stable_sort(prefix_ids.begin(), prefix_ids.end(), by_weight_id);
        }

        SentenceMatches sentence =
            needle.size() >= 2 ? sentence_matches(session, needle, kind) : SentenceMatches{};
        session->matches.reserve(sentence.complete.size() + exact_ids.size() +
                                 prefix_ids.size() + sentence.partial.size());
        if (!sentence.complete.empty()) {
            for (Entry &e : sentence.complete) session->matches.push_back(std::move(e));
        }
        for (size_t id : exact_ids) session->matches.push_back(entries[id]);
        for (size_t id : prefix_ids) session->matches.push_back(entries[id]);
        if (exact_ids.empty() && sentence.complete.empty()) {
            for (Entry &e : sentence.partial) session->matches.push_back(std::move(e));
        }

        const auto frequencies = session->engine->user_frequency.frequencies(
            session->schema, raw_needle);
        if (!frequencies.empty()) {
            std::stable_sort(
                session->matches.begin(), session->matches.end(),
                [&](const Entry &lhs, const Entry &rhs) {
                    const auto lhs_frequency = frequencies.find(lhs.text);
                    const auto rhs_frequency = frequencies.find(rhs.text);
                    const double lhs_score = lhs_frequency == frequencies.end() ? 0.0 : lhs_frequency->second;
                    const double rhs_score = rhs_frequency == frequencies.end() ? 0.0 : rhs_frequency->second;
                    if (std::fabs(lhs_score - rhs_score) > 1e-9) return lhs_score > rhs_score;
                    return false;
                });
        }
    }
    for (Entry &entry : session->matches) {
        entry.source_text = entry.text;
        entry.text = display_text(entry, session->traditional);
    }
    // Prefix matching can return the same visible phrase through both its
    // short code and full code (for example 为什么: wsm/wsme).  Keep the
    // highest-ranked form only, after script conversion has produced the text
    // that the user actually sees.
    std::unordered_map<std::string, bool> seen_text;
    session->matches.erase(
        std::remove_if(session->matches.begin(), session->matches.end(),
                       [&](const Entry &entry) {
                           return !seen_text.emplace(entry.text, true).second;
                       }),
        session->matches.end());
    if (session->page * kPageSize >= session->matches.size()) {
        session->page = 0;
    }
}

bool is_key(uint32_t key, uint32_t ascii, uint32_t symbol) {
    return key == ascii || key == symbol;
}
}

fy_engine *fy_engine_create(const char *data, size_t length) {
    auto *engine = new fy_engine;
    if (data && length > 0) {
        const std::string contents(data, length);
        std::vector<Entry> raw_essay;
        std::unordered_map<std::string, std::pair<std::string, int>> primary_pinyin;
        size_t position = 0;
        int fallback_order = 0;
        while (position < contents.size()) {
            size_t end = contents.find('\n', position);
            if (end == std::string::npos) end = contents.size();
            std::string line = contents.substr(position, end - position);
            position = end + 1;
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.empty() || line[0] == '#' || line[0] == '-') continue;
            std::vector<std::string> fields;
            size_t start = 0;
            while (start <= line.size()) {
                const size_t tab = line.find('\t', start);
                fields.push_back(line.substr(start, tab == std::string::npos
                                                       ? std::string::npos
                                                       : tab - start));
                if (tab == std::string::npos) break;
                start = tab + 1;
            }
            if (fields.size() < 2 || fields[0].empty() || fields[1].empty()) continue;
            int weight = 0;
            int order = fallback_order++;
            if (fields.size() >= 3) {
                try { weight = std::stoi(fields[2]); } catch (...) { continue; }
            }
            if (fields.size() >= 5) {
                try { order = std::stoi(fields[4]); } catch (...) {}
            }
            const std::string source = fields.size() >= 4 ? fields[3] : "pinyin";
            if (source == "flypy" || source == "custom") {
                add_entry(engine, fields[0], fields[1], weight, order, Entry::Kind::Shape,
                          source == "custom");
            } else if (source == "pinyin") {
                std::string clean_code;
                clean_code.reserve(fields[1].size());
                for (char ch : lower_ascii(fields[1])) {
                    if (ch >= 'a' && ch <= 'z') clean_code.push_back(ch);
                }
                if (clean_code.empty()) continue;
                add_entry(engine, fields[0], clean_code, weight, order, Entry::Kind::Pinyin);
                const auto chars = utf8_chars(fields[0]);
                if (chars.size() == 1) {
                    const auto existing = primary_pinyin.find(chars[0]);
                    if (existing == primary_pinyin.end() ||
                        weight > existing->second.second ||
                        (weight == existing->second.second &&
                         existing->second.first.size() == 1 && clean_code.size() > 1)) {
                        primary_pinyin[chars[0]] = {clean_code, weight};
                    }
                }
                const std::string encoded = flypy_syllable(clean_code);
                if (!encoded.empty()) {
                    add_entry(engine, fields[0], encoded, weight, order, Entry::Kind::Phonetic);
                }
            } else if (source == "essay") {
                raw_essay.push_back({fields[0], lower_ascii(fields[1]), {}, weight, order, Entry::Kind::Pinyin, {}, false});
            }
        }
        for (const Entry &essay : raw_essay) {
            const std::string simplified_text = simplify_text(essay.text);
            if (essay.weight >= 100) {
                observe_language_model(engine, simplified_text, essay.weight);
            }
            const auto chars = utf8_chars(simplified_text);
            std::string pinyin_code;
            std::string phonetic_code;
            bool complete = true;
            if (essay.code.find('\'') != std::string::npos) {
                std::vector<std::string> syllables;
                size_t s_start = 0;
                while (s_start <= essay.code.size()) {
                    const size_t sep = essay.code.find('\'', s_start);
                    std::string syl = essay.code.substr(
                        s_start, sep == std::string::npos ? std::string::npos : sep - s_start);
                    if (!syl.empty()) syllables.push_back(std::move(syl));
                    if (sep == std::string::npos) break;
                    s_start = sep + 1;
                }
                if (syllables.size() == chars.size()) {
                    for (const std::string &syl : syllables) {
                        const std::string encoded = flypy_syllable(syl);
                        if (encoded.empty()) { complete = false; break; }
                        pinyin_code += syl;
                        phonetic_code += encoded;
                    }
                } else {
                    complete = false;
                }
            } else {
                for (const std::string &character : chars) {
                    const auto it = primary_pinyin.find(character);
                    if (it == primary_pinyin.end()) { complete = false; break; }
                    pinyin_code += it->second.first;
                    const std::string encoded = flypy_syllable(it->second.first);
                    if (encoded.empty()) { complete = false; break; }
                    phonetic_code += encoded;
                }
            }
            if (!complete) continue;
            add_entry(engine, simplified_text, pinyin_code, essay.weight, essay.order,
                      Entry::Kind::Pinyin);
            add_entry(engine, simplified_text, phonetic_code, essay.weight, essay.order,
                      Entry::Kind::Phonetic);
        }
    }
    // A missing or unreadable dictionary is a load failure, not an empty engine.
    if (engine->entries.empty()) {
        delete engine;
        return nullptr;
    }
    rebuild_indexes(engine);
    return engine;
}

int fy_engine_set_user_data_path(fy_engine *engine, const char *path, size_t length) {
    if (!engine || !path || length == 0) return 0;
    try {
        return engine->user_frequency.configure(std::string(path, length)) ? 1 : 0;
    } catch (...) { return 0; }
}

int fy_engine_set_device_id(fy_engine *engine, const char *device_id, size_t length) {
    if (!engine || !device_id || length == 0) return 0;
    try {
        return engine->user_frequency.set_device_id(std::string(device_id, length)) ? 1 : 0;
    } catch (...) { return 0; }
}

void fy_engine_reload_user_frequency(fy_engine *engine) {
    if (!engine) return;
    try {
        engine->user_frequency.reload_all();
    } catch (...) {}
}

int fy_engine_load_translation_glossary(fy_engine *engine,
                                        const char *tsv_utf8,
                                        size_t length) {
    if (!engine || !tsv_utf8 || length == 0) return 0;
    try {
        return engine->translation_glossary.Load(std::string_view(tsv_utf8, length)) ? 1 : 0;
    } catch (...) {
        return 0;
    }
}

size_t fy_engine_lookup_translations(fy_engine *engine,
                                     const char *zh_utf8,
                                     size_t zh_len,
                                     const char **out_translations,
                                     size_t *out_translation_lens,
                                     const char **out_phonetics,
                                     size_t *out_phonetic_lens,
                                     size_t max_results) {
    if (!engine || !zh_utf8 || zh_len == 0 || max_results == 0 ||
        engine->translation_glossary.Empty()) {
        return 0;
    }
    try {
        const std::string simplified = simplify_text(std::string(zh_utf8, zh_len));
        const auto *entry = engine->translation_glossary.Find(simplified);
        if (!entry) return 0;
        const size_t count = std::min(max_results, entry->items.size());
        for (size_t i = 0; i < count; ++i) {
            if (out_translations) out_translations[i] = entry->items[i].english.data();
            if (out_translation_lens) out_translation_lens[i] = entry->items[i].english.size();
            if (out_phonetics) out_phonetics[i] = entry->items[i].phonetic.data();
            if (out_phonetic_lens) out_phonetic_lens[i] = entry->items[i].phonetic.size();
        }
        return count;
    } catch (...) {
        return 0;
    }
}

void fy_engine_destroy(fy_engine *engine) {
    delete engine;
}

fy_session *fy_session_create(fy_engine *engine) {
    if (!engine) return nullptr;
    auto *session = new fy_session();
    session->engine = engine;
    return session;
}

void fy_session_destroy(fy_session *session) {
    delete session;
}

void fy_session_reset(fy_session *session) {
    if (!session) {
        return;
    }
    session->code.clear();
    session->commit.clear();
    session->exported_commit.clear();
    session->commit_cursor_back = 0;
    session->matches.clear();
    session->exported.clear();
    session->exported_comments.clear();
    session->page = 0;
    session->highlighted = 0;
    session->previous_literal = 0;
}

void fy_session_note_host_text(fy_session *session, const char *text, size_t length) {
    if (!session) return;
    const unsigned char last =
        text && length ? static_cast<unsigned char>(text[length - 1]) : 0;
    session->previous_literal = last >= 0x20 && last <= 0x7E ? last : 0;
}

int fy_session_process_key(fy_session *session, uint32_t key, uint32_t modifiers) {
    if (!session) {
        return 0;
    }
    session->commit.clear();
    session->commit_cursor_back = 0;
    if (key >= 0xFFE1 && key <= 0xFFEE) {
        return 0;
    }
    const uint32_t previous_literal = session->previous_literal;
    session->previous_literal = 0;

    if ((modifiers & (kModifierControl | kModifierOption)) != 0) {
        return 0;
    }
    if (session->ascii_mode) {
        return 0;
    }
    const bool is_calc_mode = !session->code.empty() && session->code[0] == '=';
    const bool is_cmd_mode = !session->code.empty() && session->code[0] == ';';
    if (!session->code.empty() &&
        (key == kKeyPageUp || key == kKeyPageDown ||
         (!is_calc_mode && (key == '-' || key == '=' || key == '+')))) {
        fy_session_page(session, (key == kKeyPageUp || key == '-') ? -1 : 1);
        // A paging key is handled even when already at a boundary or when
        // the current code has no candidates. Never leak it to the host.
        return 1;
    }
    if (key == kKeyPageUp || key == kKeyPageDown) {
        return 0;
    }
    if (key == kKeyLeft || key == kKeyUp || key == kKeyRight || key == kKeyDown) {
        if (session->matches.empty()) return 0;
        const size_t last = session->matches.size() - 1;
        if (key == kKeyLeft || key == kKeyUp) {
            if (session->highlighted == 0) return 0;
            --session->highlighted;
        } else {
            if (session->highlighted >= last) return 0;
            ++session->highlighted;
        }
        session->page = session->highlighted / kPageSize;
        return 1;
    }
    if (is_key(key, 0x08, kKeyBackspace)) {
        if (session->code.empty()) {
            return 0;
        }
        session->code.pop_back();
        refresh(session);
        return 1;
    }
    if (is_key(key, 0x1B, kKeyEscape)) {
        if (session->code.empty()) {
            return 0;
        }
        fy_session_reset(session);
        return 1;
    }
    if (key >= '1' && key <= '9' && !session->code.empty() && !is_calc_mode) {
        return fy_session_select_candidate(session, key - '1');
    }
    if (is_key(key, 0x0D, kKeyReturn)) {
        if (session->code.empty()) return 0;
        if ((is_calc_mode || is_cmd_mode) && !session->matches.empty()) {
            return fy_session_select_candidate(
                session, session->highlighted % kPageSize);
        }
        const std::string code = session->code;
        fy_session_reset(session);
        session->commit = code;
        return 1;
    }
    if (key == 0x20) {
        if (session->code.empty() && session->full_shape) {
            session->commit = full_width_character(key);
            return 1;
        }
        return session->matches.empty()
                   ? 0
                   : fy_session_select_candidate(
                         session, session->highlighted % kPageSize);
    }
    if (key >= 0x20 && key <= 0x7E) {
        if (session->code.empty() && (key == '=' || key == ';')) {
            session->code.push_back(static_cast<char>(key));
            refresh(session);
            return 1;
        }
        if (is_calc_mode) {
            if (key == '=') {
                if (session->code.size() == 1) {
                    const std::string eq = session->full_shape
                                               ? full_width_character('=')
                                               : "=";
                    fy_session_reset(session);
                    session->commit = eq + eq;
                    return 1;
                }
                if (!session->matches.empty()) {
                    return fy_session_select_candidate(
                        session, session->highlighted % kPageSize);
                }
                const std::string raw = session->code;
                fy_session_reset(session);
                session->commit = raw;
                return 1;
            }
            const bool is_expr_char =
                (key >= '0' && key <= '9') || key == '.' || key == '+' ||
                key == '-' || key == '*' || key == '/' || key == '%' ||
                key == '^' || key == '(' || key == ')' || key == ',' ||
                (key >= 'a' && key <= 'z') || (key >= 'A' && key <= 'Z');
            if (is_expr_char) {
                session->code.push_back(static_cast<char>(key));
                refresh(session);
                return 1;
            }
        }
        if (key == '~') {
            if (session->code.empty() || session->matches.empty()) {
                return 0;
            }
        }
        const bool letter = (key >= 'a' && key <= 'z') ||
                            (key >= 'A' && key <= 'Z');
        if (is_cmd_mode && letter) {
            const std::string candidate_cmd =
                session->code.substr(1) + static_cast<char>(key);
            if (windwhisper::HasPrefixCommandMatch(candidate_cmd)) {
                session->code.push_back(static_cast<char>(key));
                refresh(session);
                return 1;
            }
            // No prefix command matches: commit the semicolon and fall back to
            // normal Chinese composition with the accumulated letters.
            const std::string semicolon =
                (session->ascii_punct && !session->full_shape)
                    ? ";"
                    : "\xEF\xBC\x9B";
            fy_session_reset(session);
            session->commit = semicolon;
            for (char ch : candidate_cmd) {
                session->code.push_back(ch);
            }
            refresh(session);
            return 1;
        }
        const bool pinyin_separator = key == '\'' &&
                                      session->schema == "fullPinyin" &&
                                      !session->code.empty();
        if (!letter && !pinyin_separator && key != '~') {
            const bool was_composing = !session->code.empty();
            if (was_composing &&
                (session->matches.empty() ||
                 !fy_session_select_candidate(
                     session, session->highlighted % kPageSize))) {
                return 0;
            }
            const std::string literal(1, static_cast<char>(key));
            const PunctuationResult punct = punctuation_result(
                session, key, was_composing ? 0 : previous_literal);
            if (punct.text.empty() || punct.text == literal) session->previous_literal = key;
            if (punct.text.empty() && session->commit.empty()) return 0;
            session->commit += punct.text.empty() ? literal : punct.text;
            session->commit_cursor_back = punct.cursor_back;
            return 1;
        }
        const bool shape = session->schema == "flypy" || session->schema == "flypyShape";
        // A fifth letter starts a new code after committing the first
        // candidate of a complete four-key shape code. Reverse lookup and
        // longer custom codes without an exact four-key match stay intact.
        if (shape && letter && session->code.size() == 4 &&
            session->code.find('~') == std::string::npos &&
            !session->matches.empty() &&
            std::any_of(session->matches.begin(), session->matches.end(),
                        [&](const Entry &entry) { return entry.code == session->code; })) {
            session->page = 0;
            fy_session_select_candidate(session, 0);
        }
        session->code.push_back(static_cast<char>(key));
        refresh(session);
        if (shape && session->code.find('~') == std::string::npos &&
            session->code.size() >= 4 && !session->matches.empty()) {
            // The consolidated dictionary can contain the same phrase/code
            // in both its short-code and full-code sections.  Treat duplicate
            // text rows as one candidate so a four-key phrase still commits
            // automatically, while genuinely ambiguous codes continue to
            // show the candidate window.
            const std::string &first = session->matches.front().text;
            const bool same_text = std::all_of(
                session->matches.begin(), session->matches.end(),
                [&](const Entry &entry) { return entry.text == first; });
            if (same_text) return fy_session_select_candidate(session, 0);
        }
        return 1;
    }
    return 0;
}

int fy_session_select_candidate(fy_session *session, size_t index) {
    if (!session) {
        return 0;
    }
    const size_t absolute_index = session->page * kPageSize + index;
    if (absolute_index >= session->matches.size()) {
        return 0;
    }
    const Entry &selected = session->matches[absolute_index];
    if (!session->code.empty() && session->code[0] != '=' &&
        session->code[0] != ';') {
        session->engine->user_frequency.record(
            session->schema == "flypy" ? "flypyShape" : session->schema,
            lower_ascii(session->code), selected.source_text);
    }
    session->commit = selected.text;
    session->commit_cursor_back = 0;
    session->previous_literal = 0;
    session->code.clear();
    session->matches.clear();
    session->page = 0;
    session->highlighted = 0;
    return 1;
}

int fy_session_page(fy_session *session, int delta) {
    if (!session) {
        return 0;
    }
    const size_t page_count = (session->matches.size() + kPageSize - 1) / kPageSize;
    if (page_count == 0) {
        return 0;
    }
    long page = static_cast<long>(session->page) + delta;
    page = std::max(0L, std::min(page, static_cast<long>(page_count) - 1));
    if (static_cast<size_t>(page) == session->page) {
        return 0;
    }
    session->page = static_cast<size_t>(page);
    session->highlighted = session->page * kPageSize;
    return 1;
}

int fy_session_set_option(
    fy_session *session, const char *name, size_t name_length, int value) {
    if (!session || !name) {
        return 0;
    }
    const std::string option(name, name_length);
    if (option == "ascii_mode") {
        session->ascii_mode = value != 0;
        session->previous_literal = 0;
    } else if (option == "traditional") {
        session->traditional = value != 0;
        for (Entry &entry : session->matches) {
            entry.text = display_text(entry, session->traditional);
        }
    } else if (option == "full_shape") {
        session->full_shape = value != 0;
    } else if (option == "ascii_punct") {
        session->ascii_punct = value != 0;
    } else if (option == "auto_pair_punct") {
        session->auto_pair_punct = value != 0;
    } else if (option == "punct_bracket") {
        session->punct_bracket = value != 0;
    } else if (option == "punct_angle") {
        session->punct_angle = value != 0;
    } else if (option == "punct_backslash") {
        session->punct_backslash = value != 0;
    } else if (option == "punct_caret") {
        session->punct_caret = value != 0;
    } else if (option == "punct_underscore") {
        session->punct_underscore = value != 0;
    } else if (option == "punct_yuan") {
        session->punct_yuan = value != 0;
    } else if (option == "show_english_gloss") {
        session->show_english_gloss = value != 0;
    } else if (option == "show_phonetic") {
        session->show_phonetic = value != 0;
    } else {
        return 0;
    }
    return 1;
}

int fy_session_select_schema(
    fy_session *session, const char *schema, size_t schema_length) {
    if (!session || !schema) {
        return 0;
    }
    const std::string selected(schema, schema_length);
    if (selected != "fullPinyin" && selected != "flypyPhonetic" &&
        selected != "flypy" && selected != "flypyShape") {
        return 0;
    }
    session->schema = selected == "flypyShape" ? "flypyShape" : selected;
    fy_session_reset(session);
    return 1;
}

int fy_session_snapshot(fy_session *session, fy_snapshot *out) {
    if (!session || !out) {
        return 0;
    }
    std::memset(out, 0, sizeof(*out));
    session->exported_commit = std::move(session->commit);
    session->commit.clear();
    out->commit = session->exported_commit.data();
    out->commit_len = session->exported_commit.size();
    out->commit_cursor_back = session->commit_cursor_back;
    session->commit_cursor_back = 0;
    out->composition = session->code.data();
    out->composition_len = session->code.size();
    out->cursor = session->code.size();
    out->page = session->page;
    out->highlighted = session->highlighted % kPageSize;
    out->page_count = (session->matches.size() + kPageSize - 1) / kPageSize;
    out->is_last_page = out->page_count == 0 || session->page + 1 >= out->page_count;
    out->is_composing = !session->code.empty();
    out->ascii_mode = session->ascii_mode ? 1 : 0;

    session->exported.clear();
    session->exported_comments.clear();
    const size_t begin = session->page * kPageSize;
    const size_t end = std::min(begin + kPageSize, session->matches.size());
    const size_t count = end > begin ? end - begin : 0;
    session->exported.reserve(count);
    session->exported_comments.reserve(count);
    const bool reverse_lookup = session->code.find('~') != std::string::npos;
    const bool allow_gloss =
        session->show_english_gloss &&
        !session->engine->translation_glossary.Empty() &&
        !session->code.empty() &&
        session->code[0] != '=' &&
        session->code[0] != ';';
    for (size_t index = begin; index < end; ++index) {
        const Entry &entry = session->matches[index];
        if (reverse_lookup) {
            session->exported_comments.push_back(entry.code);
        } else if (!entry.comment.empty()) {
            session->exported_comments.push_back(entry.comment);
        } else if (allow_gloss) {
            const std::string key = entry.source_text.empty()
                                        ? simplify_text(entry.text)
                                        : entry.source_text;
            session->exported_comments.push_back(
                session->engine->translation_glossary.FirstGloss(key, session->show_phonetic));
        } else {
            session->exported_comments.emplace_back();
        }
    }
    for (size_t index = begin; index < end; ++index) {
        const Entry &entry = session->matches[index];
        const std::string &comment = session->exported_comments[index - begin];
        session->exported.push_back({entry.text.data(), entry.text.size(),
                                     comment.data(), comment.size()});
    }
    out->candidates = session->exported.data();
    out->candidate_count = session->exported.size();
    return 1;
}


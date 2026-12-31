#include "fy_context_model.h"

#include "onnxruntime_c_api.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fstream>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <string_view>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

constexpr int64_t kEosId = 1;
constexpr int64_t kBosId = 2;
constexpr int64_t kUnkId = 3;
constexpr int64_t kMaskId = 4;
constexpr size_t kVocabSize = 32000;
constexpr int kContextTokens = 32;
constexpr int kComposeContextTokens = 39;
constexpr int kComposeMaxPositions = 25;
constexpr int kNumDecoderLayers = 2;
constexpr int kNumEncCacheLayers = 8;
constexpr int kNumHeads = 4;
constexpr int kHeadDim = 64;
constexpr int kHiddenDim = 256;

bool ReadFileBytes(const std::string &path, std::string &out, std::string &err) {
    std::ifstream ifs(path, std::ios::binary | std::ios::ate);
    if (!ifs) {
        err = "Unable to open file: " + path;
        return false;
    }
    const std::streamsize size = ifs.tellg();
    if (size < 0) {
        err = "Unable to size file: " + path;
        return false;
    }
    out.resize(static_cast<size_t>(size));
    ifs.seekg(0, std::ios::beg);
    if (size > 0 && !ifs.read(&out[0], size)) {
        err = "Unable to read file: " + path;
        return false;
    }
    return true;
}

void AppendCodepointUTF8(uint32_t cp, std::string &out) {
    if (cp <= 0x7F) {
        out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
        out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

size_t UTF8CharByteLength(unsigned char lead) {
    if ((lead & 0x80) == 0) return 1;
    if ((lead & 0xE0) == 0xC0) return 2;
    if ((lead & 0xF0) == 0xE0) return 3;
    if ((lead & 0xF8) == 0xF0) return 4;
    return 1;
}

std::vector<std::string> SplitUTF8Chars(std::string_view s) {
    std::vector<std::string> chars;
    size_t i = 0;
    while (i < s.size()) {
        size_t len = UTF8CharByteLength(static_cast<unsigned char>(s[i]));
        if (i + len > s.size()) len = 1;
        chars.emplace_back(s.substr(i, len));
        i += len;
    }
    return chars;
}

std::string ReplaceAll(std::string_view input, std::string_view from, std::string_view to) {
    std::string out;
    out.reserve(input.size() + 16);
    size_t pos = 0;
    while (pos < input.size()) {
        size_t found = input.find(from, pos);
        if (found == std::string_view::npos) {
            out.append(input.substr(pos));
            break;
        }
        out.append(input.substr(pos, found - pos));
        out.append(to);
        pos = found + from.size();
    }
    return out;
}

// -----------------------------------------------------------------------------
// Compact JSON Value & Parser
// -----------------------------------------------------------------------------

struct JsonValue {
    enum class Type { Null, Bool, Number, String, Array, Object };
    Type type = Type::Null;
    bool bool_val = false;
    double num_val = 0.0;
    std::string str_val;
    std::vector<JsonValue> arr_val;
    std::vector<std::pair<std::string, JsonValue>> obj_val;

    const JsonValue *Get(std::string_view key) const {
        if (type != Type::Object) return nullptr;
        for (const auto &kv : obj_val) {
            if (kv.first == key) return &kv.second;
        }
        return nullptr;
    }

    int64_t AsInt64(int64_t fallback = 0) const {
        if (type == Type::Number) return static_cast<int64_t>(std::llround(num_val));
        return fallback;
    }

    double AsDouble(double fallback = 0.0) const {
        return type == Type::Number ? num_val : fallback;
    }

    bool AsBool(bool fallback = false) const {
        return type == Type::Bool ? bool_val : fallback;
    }

    const std::string &AsString() const {
        static const std::string kEmpty;
        return type == Type::String ? str_val : kEmpty;
    }
};

class JsonParser {
public:
    explicit JsonParser(std::string_view input) : s_(input) {}

    bool Parse(JsonValue &out, std::string &err) {
        SkipWhitespace();
        if (!ParseValue(out, err)) return false;
        SkipWhitespace();
        if (pos_ != s_.size()) {
            err = "Unexpected trailing characters in JSON";
            return false;
        }
        return true;
    }

private:
    std::string_view s_;
    size_t pos_ = 0;

    void SkipWhitespace() {
        while (pos_ < s_.size()) {
            char c = s_[pos_];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                ++pos_;
            } else {
                break;
            }
        }
    }

    bool ParseHex4(uint32_t &out) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) {
            char c = s_[pos_++];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(c - 'A' + 10);
            else return false;
        }
        out = v;
        return true;
    }

    bool ParseString(std::string &out, std::string &err) {
        if (pos_ >= s_.size() || s_[pos_] != '"') {
            err = "Expected string quote";
            return false;
        }
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            char c = s_[pos_++];
            if (c == '"') return true;
            if (c == '\\') {
                if (pos_ >= s_.size()) {
                    err = "Unterminated escape in JSON string";
                    return false;
                }
                char esc = s_[pos_++];
                switch (esc) {
                    case '"': out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/': out.push_back('/'); break;
                    case 'b': out.push_back('\b'); break;
                    case 'f': out.push_back('\f'); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!ParseHex4(cp)) {
                            err = "Invalid \\u escape in JSON string";
                            return false;
                        }
                        if (cp >= 0xD800 && cp <= 0xDBFF && pos_ + 6 <= s_.size() &&
                            s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                            size_t saved = pos_;
                            pos_ += 2;
                            uint32_t low = 0;
                            if (ParseHex4(low) && low >= 0xDC00 && low <= 0xDFFF) {
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                            } else {
                                pos_ = saved;
                            }
                        }
                        AppendCodepointUTF8(cp, out);
                        break;
                    }
                    default:
                        err = "Unknown escape in JSON string";
                        return false;
                }
            } else {
                size_t start = pos_ - 1;
                while (pos_ < s_.size() && s_[pos_] != '"' && s_[pos_] != '\\') {
                    ++pos_;
                }
                out.append(s_.substr(start, pos_ - start));
            }
        }
        err = "Unterminated JSON string";
        return false;
    }

    bool ParseNumber(double &out, std::string &err) {
        size_t start = pos_;
        if (s_[pos_] == '-') ++pos_;
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        std::string tmp(s_.substr(start, pos_ - start));
        char *endptr = nullptr;
        out = std::strtod(tmp.c_str(), &endptr);
        if (endptr != tmp.c_str() + tmp.size()) {
            err = "Invalid JSON number: " + tmp;
            return false;
        }
        return true;
    }

    bool ParseValue(JsonValue &out, std::string &err) {
        SkipWhitespace();
        if (pos_ >= s_.size()) {
            err = "Unexpected end of JSON";
            return false;
        }
        char c = s_[pos_];
        if (c == '"') {
            out = JsonValue();
            out.type = JsonValue::Type::String;
            return ParseString(out.str_val, err);
        }
        if (c == '{') {
            out = JsonValue();
            out.type = JsonValue::Type::Object;
            ++pos_;
            SkipWhitespace();
            if (pos_ < s_.size() && s_[pos_] == '}') {
                ++pos_;
                return true;
            }
            while (true) {
                SkipWhitespace();
                std::string key;
                if (!ParseString(key, err)) return false;
                SkipWhitespace();
                if (pos_ >= s_.size() || s_[pos_] != ':') {
                    err = "Expected ':' in JSON object";
                    return false;
                }
                ++pos_;
                JsonValue val;
                if (!ParseValue(val, err)) return false;
                out.obj_val.emplace_back(std::move(key), std::move(val));
                SkipWhitespace();
                if (pos_ >= s_.size()) {
                    err = "Unterminated JSON object";
                    return false;
                }
                if (s_[pos_] == '}') {
                    ++pos_;
                    return true;
                }
                if (s_[pos_] != ',') {
                    err = "Expected ',' or '}' in JSON object";
                    return false;
                }
                ++pos_;
            }
        }
        if (c == '[') {
            out = JsonValue();
            out.type = JsonValue::Type::Array;
            ++pos_;
            SkipWhitespace();
            if (pos_ < s_.size() && s_[pos_] == ']') {
                ++pos_;
                return true;
            }
            while (true) {
                JsonValue item;
                if (!ParseValue(item, err)) return false;
                out.arr_val.push_back(std::move(item));
                SkipWhitespace();
                if (pos_ >= s_.size()) {
                    err = "Unterminated JSON array";
                    return false;
                }
                if (s_[pos_] == ']') {
                    ++pos_;
                    return true;
                }
                if (s_[pos_] != ',') {
                    err = "Expected ',' or ']' in JSON array";
                    return false;
                }
                ++pos_;
            }
        }
        if (c == 't' && s_.substr(pos_, 4) == "true") {
            out = JsonValue();
            out.type = JsonValue::Type::Bool;
            out.bool_val = true;
            pos_ += 4;
            return true;
        }
        if (c == 'f' && s_.substr(pos_, 5) == "false") {
            out = JsonValue();
            out.type = JsonValue::Type::Bool;
            out.bool_val = false;
            pos_ += 5;
            return true;
        }
        if (c == 'n' && s_.substr(pos_, 4) == "null") {
            out = JsonValue();
            out.type = JsonValue::Type::Null;
            pos_ += 4;
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            out = JsonValue();
            out.type = JsonValue::Type::Number;
            return ParseNumber(out.num_val, err);
        }
        err = std::string("Unexpected JSON token at byte ") + std::to_string(pos_);
        return false;
    }
};

// -----------------------------------------------------------------------------
// Unigram Tokenizer (SentencePiece / HuggingFace compatible)
// -----------------------------------------------------------------------------

class UnigramTokenizer {
public:
    struct AddedToken {
        int64_t id = 0;
        std::string content;
        bool lstrip = false;
        bool rstrip = false;
        bool special = false;
    };

    bool Load(const std::string &path, std::string &err) {
        std::string raw;
        if (!ReadFileBytes(path, raw, err)) return false;
        JsonValue root;
        if (!JsonParser(raw).Parse(root, err)) return false;

        if (const JsonValue *pre = root.Get("pre_tokenizer")) {
            if (const JsonValue *scheme = pre->Get("prepend_scheme")) {
                prepend_always_ = (scheme->AsString() == "always");
            }
            if (const JsonValue *split = pre->Get("split")) {
                split_metaspace_ = split->AsBool(true);
            }
        }

        if (const JsonValue *added = root.Get("added_tokens")) {
            for (const auto &item : added->arr_val) {
                AddedToken t;
                t.id = item.Get("id") ? item.Get("id")->AsInt64(-1) : -1;
                t.content = item.Get("content") ? item.Get("content")->AsString() : "";
                t.lstrip = item.Get("lstrip") ? item.Get("lstrip")->AsBool(false) : false;
                t.rstrip = item.Get("rstrip") ? item.Get("rstrip")->AsBool(false) : false;
                t.special = item.Get("special") ? item.Get("special")->AsBool(false) : false;
                if (t.id >= 0 && !t.content.empty()) {
                    added_tokens_.push_back(t);
                    added_ids_.push_back(t.id);
                }
            }
            std::sort(added_tokens_.begin(), added_tokens_.end(),
                      [](const AddedToken &a, const AddedToken &b) {
                          return a.content.size() > b.content.size();
                      });
        }

        const JsonValue *model = root.Get("model");
        if (!model) {
            err = "Missing tokenizer model object: " + path;
            return false;
        }
        unk_id_ = model->Get("unk_id") ? model->Get("unk_id")->AsInt64(kUnkId) : kUnkId;
        byte_fallback_ = model->Get("byte_fallback") ? model->Get("byte_fallback")->AsBool(true) : true;

        const JsonValue *vocab = model->Get("vocab");
        if (!vocab || vocab->type != JsonValue::Type::Array) {
            err = "Missing tokenizer vocab array: " + path;
            return false;
        }

        vocab_pieces_.reserve(vocab->arr_val.size());
        vocab_scores_.reserve(vocab->arr_val.size());
        byte_token_ids_.fill(-1);
        min_score_ = 0.0;

        for (size_t id = 0; id < vocab->arr_val.size(); ++id) {
            const auto &entry = vocab->arr_val[id].arr_val;
            if (entry.size() < 2) {
                vocab_pieces_.emplace_back();
                vocab_scores_.push_back(-1e9);
                continue;
            }
            const std::string &piece = entry[0].AsString();
            const double score = entry[1].AsDouble(0.0);
            vocab_pieces_.push_back(piece);
            vocab_scores_.push_back(score);
            if (score < min_score_) min_score_ = score;

            if (piece.size() == 6 && piece[0] == '<' && piece[1] == '0' &&
                (piece[2] == 'x' || piece[2] == 'X') && piece[5] == '>') {
                unsigned int byte_val = 0;
                if (std::sscanf(piece.c_str() + 3, "%2x", &byte_val) == 1 && byte_val < 256) {
                    byte_token_ids_[byte_val] = static_cast<int64_t>(id);
                }
            } else if (std::find(added_ids_.begin(), added_ids_.end(), static_cast<int64_t>(id)) ==
                       added_ids_.end()) {
                InsertTrie(piece, static_cast<int64_t>(id));
            }
        }
        unk_penalty_ = min_score_ - 10.0;
        return true;
    }

    std::vector<int64_t> Encode(std::string_view text) const {
        std::vector<int64_t> ids;
        if (text.empty()) return ids;

        // Split on added tokens first so special markers never break across pieces.
        size_t pos = 0;
        size_t chunk_start = 0;
        while (pos < text.size()) {
            const AddedToken *matched = nullptr;
            for (const auto &tok : added_tokens_) {
                if (pos + tok.content.size() <= text.size() &&
                    text.compare(pos, tok.content.size(), tok.content) == 0) {
                    matched = &tok;
                    break;
                }
            }
            if (matched) {
                size_t seg_end = pos;
                if (matched->lstrip) {
                    while (seg_end > chunk_start && text[seg_end - 1] == ' ') --seg_end;
                }
                if (seg_end > chunk_start) {
                    EncodeTextSegment(text.substr(chunk_start, seg_end - chunk_start), ids);
                }
                ids.push_back(matched->id);
                pos += matched->content.size();
                if (matched->rstrip) {
                    while (pos < text.size() && text[pos] == ' ') ++pos;
                }
                chunk_start = pos;
            } else {
                ++pos;
            }
        }
        if (chunk_start < text.size()) {
            EncodeTextSegment(text.substr(chunk_start), ids);
        }
        return ids;
    }

    size_t VocabSize() const { return vocab_pieces_.size(); }

    std::string DecodeSingleCandidateToken(size_t token_id) const {
        if (token_id >= vocab_pieces_.size()) return "";
        const std::string &piece = vocab_pieces_[token_id];
        if (piece.size() >= 2 && piece.front() == '<' && piece.back() == '>') {
            return "";
        }
        if (piece == "[@BOS@]") return "";
        // Candidate texts have no spaces inside CJK spans; strips Metaspace U+2581 and ' '.
        std::string out = ReplaceAll(piece, "\xE2\x96\x81", "");
        out.erase(std::remove(out.begin(), out.end(), ' '), out.end());
        return out;
    }

private:
    struct TrieNode {
        int64_t token_id = -1;
        std::vector<std::pair<uint8_t, int32_t>> next;
    };

    std::vector<TrieNode> trie_ = {TrieNode{}};
    std::vector<std::string> vocab_pieces_;
    std::vector<double> vocab_scores_;
    std::vector<AddedToken> added_tokens_;
    std::vector<int64_t> added_ids_;
    std::array<int64_t, 256> byte_token_ids_{};
    int64_t unk_id_ = kUnkId;
    bool byte_fallback_ = true;
    bool prepend_always_ = true;
    bool split_metaspace_ = true;
    double min_score_ = -20.0;
    double unk_penalty_ = -30.0;

    void InsertTrie(std::string_view piece, int64_t id) {
        if (piece.empty()) return;
        int32_t node = 0;
        for (unsigned char ch : piece) {
            int32_t child = -1;
            for (const auto &edge : trie_[node].next) {
                if (edge.first == ch) {
                    child = edge.second;
                    break;
                }
            }
            if (child < 0) {
                child = static_cast<int32_t>(trie_.size());
                trie_[node].next.emplace_back(ch, child);
                trie_.emplace_back();
            }
            node = child;
        }
        trie_[node].token_id = id;
    }

    int32_t StepTrie(int32_t node, uint8_t byte) const {
        for (const auto &edge : trie_[node].next) {
            if (edge.first == byte) return edge.second;
        }
        return -1;
    }

    void EncodeTextSegment(std::string_view seg, std::vector<int64_t> &out) const {
        // Normalizer: Replace " " -> "▁"
        std::string normalized = ReplaceAll(seg, " ", "\xE2\x96\x81");
        if (normalized.empty()) return;

        // Metaspace PreTokenizer
        const std::string_view kMetaspace = "\xE2\x96\x81";
        if (prepend_always_ && normalized.compare(0, kMetaspace.size(), kMetaspace) != 0) {
            normalized.insert(0, kMetaspace);
        }

        if (!split_metaspace_) {
            ViterbiChunk(normalized, out);
            return;
        }

        // Split right before each "▁" boundary after index 0.
        size_t chunk_begin = 0;
        size_t search_pos = (normalized.compare(0, kMetaspace.size(), kMetaspace) == 0)
                                ? kMetaspace.size()
                                : 0;
        while (search_pos < normalized.size()) {
            size_t found = normalized.find(kMetaspace, search_pos);
            if (found == std::string::npos) break;
            if (found > chunk_begin) {
                ViterbiChunk(std::string_view(normalized).substr(chunk_begin, found - chunk_begin), out);
            }
            chunk_begin = found;
            search_pos = found + kMetaspace.size();
        }
        if (chunk_begin < normalized.size()) {
            ViterbiChunk(std::string_view(normalized).substr(chunk_begin), out);
        }
    }

    void ViterbiChunk(std::string_view chunk, std::vector<int64_t> &out) const {
        if (chunk.empty()) return;
        const size_t n = chunk.size();
        const double kNegInf = -1e18;
        std::vector<double> best_score(n + 1, kNegInf);
        std::vector<int64_t> best_id(n + 1, unk_id_);
        std::vector<size_t> best_prev(n + 1, 0);
        best_score[0] = 0.0;

        for (size_t i = 0; i < n;) {
            size_t char_len = UTF8CharByteLength(static_cast<unsigned char>(chunk[i]));
            if (i + char_len > n) char_len = 1;

            if (best_score[i] > kNegInf * 0.5) {
                int32_t node = 0;
                bool has_single_char_match = false;
                for (size_t k = i; k < n; ++k) {
                    node = StepTrie(node, static_cast<uint8_t>(chunk[k]));
                    if (node < 0) break;
                    int64_t tid = trie_[node].token_id;
                    if (tid >= 0) {
                        size_t end = k + 1;
                        // Ensure token ends cleanly on a UTF-8 char boundary.
                        if (end == n || (static_cast<unsigned char>(chunk[end]) & 0xC0) != 0x80) {
                            if (end == i + char_len) has_single_char_match = true;
                            double cand = best_score[i] + vocab_scores_[static_cast<size_t>(tid)];
                            if (cand > best_score[end]) {
                                best_score[end] = cand;
                                best_id[end] = tid;
                                best_prev[end] = i;
                            }
                        }
                    }
                }
                if (!has_single_char_match) {
                    size_t end = i + char_len;
                    double cand = best_score[i] + unk_penalty_;
                    if (cand > best_score[end]) {
                        best_score[end] = cand;
                        best_id[end] = unk_id_;
                        best_prev[end] = i;
                    }
                }
            }
            i += char_len;
        }

        std::vector<std::pair<size_t, size_t>> ranges;
        std::vector<int64_t> reversed_ids;
        for (size_t cur = n; cur > 0;) {
            size_t prev = best_prev[cur];
            reversed_ids.push_back(best_id[cur]);
            ranges.emplace_back(prev, cur);
            cur = prev;
        }

        // Expand <unk> spans into UTF-8 <0xXX> tokens when byte_fallback is enabled.
        for (size_t idx = reversed_ids.size(); idx-- > 0;) {
            int64_t tid = reversed_ids[idx];
            if (tid == unk_id_ && byte_fallback_) {
                auto [start, end] = ranges[idx];
                bool all_mapped = true;
                for (size_t b = start; b < end; ++b) {
                    if (byte_token_ids_[static_cast<unsigned char>(chunk[b])] < 0) {
                        all_mapped = false;
                        break;
                    }
                }
                if (all_mapped) {
                    for (size_t b = start; b < end; ++b) {
                        out.push_back(byte_token_ids_[static_cast<unsigned char>(chunk[b])]);
                    }
                    continue;
                }
            }
            out.push_back(tid);
        }
    }
};

// -----------------------------------------------------------------------------
// OrtApi Wrapper + RAII Helpers
// -----------------------------------------------------------------------------

struct OrtValueDeleter {
    const OrtApi *api = nullptr;
    void operator()(OrtValue *v) const {
        if (v && api) api->ReleaseValue(v);
    }
};
using UniqueOrtValue = std::unique_ptr<OrtValue, OrtValueDeleter>;

bool CheckOrtStatus(const OrtApi *api, OrtStatus *status, std::string &err) {
    if (!status) return true;
    const char *msg = api->GetErrorMessage(status);
    err = msg ? msg : "ONNX Runtime error";
    api->ReleaseStatus(status);
    return false;
}

template <typename T>
UniqueOrtValue MakeTensor(const OrtApi *api,
                          OrtMemoryInfo *mem,
                          const std::vector<T> &storage,
                          const std::vector<int64_t> &shape,
                          ONNXTensorElementDataType elem_type,
                          std::string &err) {
    static uint8_t kEmptyDummy[64] = {};
    void *data_ptr = storage.empty() ? static_cast<void *>(kEmptyDummy)
                                     : const_cast<void *>(static_cast<const void *>(storage.data()));
    size_t byte_len = storage.size() * sizeof(T);
    OrtValue *raw = nullptr;
    OrtStatus *st = api->CreateTensorWithDataAsOrtValue(
        mem, data_ptr, byte_len, shape.empty() ? nullptr : shape.data(), shape.size(), elem_type, &raw);
    if (!CheckOrtStatus(api, st, err)) return UniqueOrtValue(nullptr, OrtValueDeleter{api});
    return UniqueOrtValue(raw, OrtValueDeleter{api});
}

// Helper taking a caller-owned uint8_t reference so pointer outlives CreateTensor call through OrtRun.
UniqueOrtValue MakeScalarBoolFromRef(const OrtApi *api,
                                     OrtMemoryInfo *mem,
                                     uint8_t &backing,
                                     std::string &err) {
    OrtValue *raw = nullptr;
    OrtStatus *st = api->CreateTensorWithDataAsOrtValue(
        mem, &backing, sizeof(uint8_t), nullptr, 0, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL, &raw);
    if (!CheckOrtStatus(api, st, err)) return UniqueOrtValue(nullptr, OrtValueDeleter{api});
    return UniqueOrtValue(raw, OrtValueDeleter{api});
}

}  // namespace

struct fy_context_model {
    struct CachedContext {
        std::vector<int64_t> head;
        std::array<int64_t, 2> ctx_tail{-1, -1};
        std::vector<float> present_0;
        std::vector<float> present_1;
        std::vector<float> present_2;
        std::vector<float> present_3;
        std::vector<float> cross_k_out;
        std::vector<float> cross_v_out;
        std::vector<uint8_t> cross_mask_out;
        int64_t cross_len = 0;
        bool valid = false;
    };

    struct NextWordTable {
        int64_t end_id = kEosId;
        int max_word_tokens = 6;
        size_t num_tokens = kVocabSize;
        std::vector<uint8_t> zh_allowed;
        std::vector<uint8_t> marks_zh;
        std::vector<uint8_t> is_mark;
        std::vector<std::string> text_zh;
        std::vector<int> chars_zh;
    };

    struct CompVocabTable {
        std::string context_prefix;
        int64_t tone_stride = 3833;
        int max_slots = 24;
        size_t num_chars = 0;
        int old_chars = 0;
        std::unordered_map<std::string, int> unit_ids;
        std::vector<std::string> unit_names;
        std::vector<uint8_t> hant_ok;
        // Syllable -> list of char indices in `chars`
        std::unordered_map<std::string, std::vector<int>> py_old;
        std::unordered_map<std::string, std::vector<int>> py_hant;
        // Candidate token -> char indices (up to 8) + length
        int max_tok_chars = 8;
        std::vector<int> tok_chars;
        std::vector<int> tok_len;
        std::vector<std::string> tok_texts;
        // Cache: (lang << 16 | unit_id) -> bitmap (size = num_chars)
        std::unordered_map<uint32_t, std::vector<uint8_t>> unit_mask_cache;

        const std::vector<uint8_t> &MaskRow(int lang, int unit_id) {
            uint32_t key = (static_cast<uint32_t>(lang) << 16) | static_cast<uint32_t>(unit_id);
            auto it = unit_mask_cache.find(key);
            if (it != unit_mask_cache.end()) return it->second;

            std::vector<uint8_t> row(num_chars, 0);
            if (unit_id > 0 && static_cast<size_t>(unit_id) < unit_names.size()) {
                const std::string &spec = unit_names[static_cast<size_t>(unit_id)];
                size_t colon = spec.find(':');
                if (colon != std::string::npos) {
                    std::string kind = spec.substr(0, colon);
                    std::string syl = spec.substr(colon + 1);
                    if (kind == "f" || kind == "p") {
                        const bool exact = (kind == "f");
                        const auto &table = (lang == 0) ? py_old : py_hant;
                        for (const auto &kv : table) {
                            bool match = exact ? (kv.first == syl)
                                               : (kv.first.compare(0, syl.size(), syl) == 0);
                            if (match) {
                                for (int ci : kv.second) {
                                    if (ci >= 0 && static_cast<size_t>(ci) < num_chars) {
                                        row[static_cast<size_t>(ci)] = 1;
                                    }
                                }
                            }
                        }
                    }
                }
                if (lang == 0) {
                    for (int ci = old_chars; static_cast<size_t>(ci) < num_chars; ++ci) {
                        row[static_cast<size_t>(ci)] = 0;
                    }
                } else {
                    for (size_t ci = 0; ci < num_chars; ++ci) {
                        row[ci] &= hant_ok[ci];
                    }
                }
            }
            auto [inserted, _] = unit_mask_cache.emplace(key, std::move(row));
            return inserted->second;
        }
    };

    std::atomic<uint64_t> cancel_epoch{0};
    std::mutex mu;
    void *ort_handle = nullptr;
    const OrtApi *api = nullptr;
    OrtEnv *env = nullptr;
    OrtSessionOptions *opts = nullptr;
    OrtSession *session = nullptr;
    OrtMemoryInfo *cpu_mem = nullptr;

    UnigramTokenizer tok;
    UnigramTokenizer ctok;
    NextWordTable next_table;
    CompVocabTable comp_table;
    CachedContext ctx_cache;

    ~fy_context_model() {
        if (api) {
            if (cpu_mem) api->ReleaseMemoryInfo(cpu_mem);
            if (session) api->ReleaseSession(session);
            if (opts) api->ReleaseSessionOptions(opts);
            if (env) api->ReleaseEnv(env);
        }
        if (ort_handle) {
            dlclose(ort_handle);
        }
    }

    bool RunContextMode(const std::vector<int64_t> &head,
                        CachedContext &out,
                        std::string &err) {
        if (ctx_cache.valid && ctx_cache.head == head) {
            out = ctx_cache;
            return true;
        }

        const int64_t L = static_cast<int64_t>(head.size());
        std::array<int64_t, 2> tail = {
            L >= 3 ? head[static_cast<size_t>(L - 3)] : -1,
            L >= 2 ? head[static_cast<size_t>(L - 2)] : kBosId,
        };

        uint8_t is_step_val = 0;
        std::vector<int64_t> unit_ids(head.size(), 0);
        std::vector<float> empty_f;
        std::vector<uint8_t> empty_b;
        std::vector<int64_t> marker_pos = {0};
        std::vector<int64_t> ctx_tail_vec = {tail[0], tail[1]};

        UniqueOrtValue t_is_step = MakeScalarBoolFromRef(api, cpu_mem, is_step_val, err);
        UniqueOrtValue t_input_ids = MakeTensor(api, cpu_mem, head, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        UniqueOrtValue t_unit_ids = MakeTensor(api, cpu_mem, unit_ids, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        UniqueOrtValue t_past_ek = MakeTensor(api, cpu_mem, empty_f, {kNumEncCacheLayers, 1, kNumHeads, 0, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_past_ev = MakeTensor(api, cpu_mem, empty_f, {kNumEncCacheLayers, 1, kNumHeads, 0, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_past_ck = MakeTensor(api, cpu_mem, empty_f, {1, 1, kNumHeads, 0, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_past_cv = MakeTensor(api, cpu_mem, empty_f, {1, 1, kNumHeads, 0, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_past_mask = MakeTensor(api, cpu_mem, empty_b, {1, 0}, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL, err);
        UniqueOrtValue t_marker = MakeTensor(api, cpu_mem, marker_pos, {1, 1}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        UniqueOrtValue t_tail = MakeTensor(api, cpu_mem, ctx_tail_vec, {1, 2}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        if (!t_is_step || !t_input_ids || !t_unit_ids || !t_past_ek || !t_past_ev ||
            !t_past_ck || !t_past_cv || !t_past_mask || !t_marker || !t_tail) {
            return false;
        }

        const char *in_names[] = {
            "is_step", "input_ids", "unit_ids", "past_enc_k", "past_enc_v",
            "past_choice_k", "past_choice_v", "past_mask", "marker_pos", "ctx_tail"
        };
        const OrtValue *in_vals[] = {
            t_is_step.get(), t_input_ids.get(), t_unit_ids.get(), t_past_ek.get(), t_past_ev.get(),
            t_past_ck.get(), t_past_cv.get(), t_past_mask.get(), t_marker.get(), t_tail.get()
        };
        const char *out_names[] = {
            "present_0", "present_1", "present_2", "present_3",
            "cross_k_out", "cross_v_out", "cross_mask_out"
        };
        OrtValue *raw_outs[7] = {};
        OrtStatus *st = api->Run(session, nullptr, in_names, in_vals, 10, out_names, 7, raw_outs);
        if (!CheckOrtStatus(api, st, err)) return false;

        std::array<UniqueOrtValue, 7> outs = {
            UniqueOrtValue(raw_outs[0], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[1], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[2], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[3], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[4], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[5], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[6], OrtValueDeleter{api}),
        };

        auto CopyFloat = [&](OrtValue *v, std::vector<float> &dst) -> bool {
            OrtTensorTypeAndShapeInfo *info = nullptr;
            if (!CheckOrtStatus(api, api->GetTensorTypeAndShape(v, &info), err)) return false;
            size_t count = 0;
            OrtStatus *cst = api->GetTensorShapeElementCount(info, &count);
            api->ReleaseTensorTypeAndShapeInfo(info);
            if (!CheckOrtStatus(api, cst, err)) return false;
            float *ptr = nullptr;
            if (!CheckOrtStatus(api, api->GetTensorMutableData(v, reinterpret_cast<void **>(&ptr)), err)) return false;
            dst.assign(ptr, ptr + count);
            return true;
        };

        CachedContext res;
        res.head = head;
        res.ctx_tail = tail;
        if (!CopyFloat(outs[0].get(), res.present_0) ||
            !CopyFloat(outs[1].get(), res.present_1) ||
            !CopyFloat(outs[2].get(), res.present_2) ||
            !CopyFloat(outs[3].get(), res.present_3) ||
            !CopyFloat(outs[4].get(), res.cross_k_out) ||
            !CopyFloat(outs[5].get(), res.cross_v_out)) {
            return false;
        }

        OrtTensorTypeAndShapeInfo *minfo = nullptr;
        if (!CheckOrtStatus(api, api->GetTensorTypeAndShape(outs[6].get(), &minfo), err)) return false;
        size_t mcount = 0;
        OrtStatus *mcst = api->GetTensorShapeElementCount(minfo, &mcount);
        api->ReleaseTensorTypeAndShapeInfo(minfo);
        if (!CheckOrtStatus(api, mcst, err)) return false;
        uint8_t *mptr = nullptr;
        if (!CheckOrtStatus(api, api->GetTensorMutableData(outs[6].get(), reinterpret_cast<void **>(&mptr)), err)) return false;
        res.cross_mask_out.assign(mptr, mptr + mcount);
        res.cross_len = static_cast<int64_t>(mcount);
        res.valid = true;

        ctx_cache = res;
        out = std::move(res);
        return true;
    }

    bool RunDecoderStep(const std::vector<int64_t> &prev,
                        int64_t step_pos,
                        int64_t past_len,
                        const std::vector<float> &dec_past_k,
                        const std::vector<float> &dec_past_v,
                        const std::vector<uint8_t> &dec_past_mask,
                        const std::vector<float> &cross_k_1,
                        const std::vector<float> &cross_v_1,
                        const std::vector<uint8_t> &cross_mask_1,
                        int64_t cross_len,
                        bool is_compose_decoder,
                        const std::vector<float> &slot_x,
                        std::vector<float> &out_logits,
                        std::vector<float> &out_pk,
                        std::vector<float> &out_pv,
                        std::string &err) {
        const int64_t N = static_cast<int64_t>(prev.size());
        uint8_t is_step_val = 1;
        uint8_t dec_comp_val = is_compose_decoder ? 1 : 0;
        std::vector<int64_t> pos_vec(static_cast<size_t>(N), step_pos);

        // Tile cross_k / cross_v across batch N along axis 1: [2, N, 4, cross_len, 64]
        const size_t plane = static_cast<size_t>(kNumHeads) * static_cast<size_t>(cross_len) * kHeadDim;
        std::vector<float> ck_batch(static_cast<size_t>(kNumDecoderLayers) * static_cast<size_t>(N) * plane);
        std::vector<float> cv_batch(ck_batch.size());
        std::vector<uint8_t> cm_batch(static_cast<size_t>(N) * static_cast<size_t>(cross_len));
        for (int layer = 0; layer < kNumDecoderLayers; ++layer) {
            const float *src_k = cross_k_1.data() + static_cast<size_t>(layer) * plane;
            const float *src_v = cross_v_1.data() + static_cast<size_t>(layer) * plane;
            float *dst_k_base = ck_batch.data() + static_cast<size_t>(layer) * static_cast<size_t>(N) * plane;
            float *dst_v_base = cv_batch.data() + static_cast<size_t>(layer) * static_cast<size_t>(N) * plane;
            for (int64_t b = 0; b < N; ++b) {
                std::memcpy(dst_k_base + static_cast<size_t>(b) * plane, src_k, plane * sizeof(float));
                std::memcpy(dst_v_base + static_cast<size_t>(b) * plane, src_v, plane * sizeof(float));
            }
        }
        for (int64_t b = 0; b < N; ++b) {
            std::memcpy(cm_batch.data() + static_cast<size_t>(b) * static_cast<size_t>(cross_len),
                        cross_mask_1.data(),
                        static_cast<size_t>(cross_len));
        }

        UniqueOrtValue t_is_step = MakeScalarBoolFromRef(api, cpu_mem, is_step_val, err);
        UniqueOrtValue t_dec_comp = MakeScalarBoolFromRef(api, cpu_mem, dec_comp_val, err);
        UniqueOrtValue t_prev = MakeTensor(api, cpu_mem, prev, {N}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        UniqueOrtValue t_pos = MakeTensor(api, cpu_mem, pos_vec, {N}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
        UniqueOrtValue t_dpk = MakeTensor(api, cpu_mem, dec_past_k, {kNumDecoderLayers, N, kNumHeads, past_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_dpv = MakeTensor(api, cpu_mem, dec_past_v, {kNumDecoderLayers, N, kNumHeads, past_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_dpm = MakeTensor(api, cpu_mem, dec_past_mask, {N, past_len}, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL, err);
        UniqueOrtValue t_ck = MakeTensor(api, cpu_mem, ck_batch, {kNumDecoderLayers, N, kNumHeads, cross_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_cv = MakeTensor(api, cpu_mem, cv_batch, {kNumDecoderLayers, N, kNumHeads, cross_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
        UniqueOrtValue t_cm = MakeTensor(api, cpu_mem, cm_batch, {N, cross_len}, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL, err);

        UniqueOrtValue t_slot_x(nullptr, OrtValueDeleter{api});
        if (is_compose_decoder) {
            t_slot_x = MakeTensor(api, cpu_mem, slot_x, {N, kHiddenDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
            if (!t_slot_x) return false;
        }

        if (!t_is_step || !t_dec_comp || !t_prev || !t_pos || !t_dpk || !t_dpv ||
            !t_dpm || !t_ck || !t_cv || !t_cm) {
            return false;
        }

        std::vector<const char *> in_names = {
            "is_step", "prev", "pos", "dec_past_k", "dec_past_v",
            "dec_past_mask", "cross_k", "cross_v", "cross_mask"
        };
        std::vector<const OrtValue *> in_vals = {
            t_is_step.get(), t_prev.get(), t_pos.get(), t_dpk.get(), t_dpv.get(),
            t_dpm.get(), t_ck.get(), t_cv.get(), t_cm.get()
        };
        if (is_compose_decoder) {
            in_names.push_back("dec_comp");
            in_vals.push_back(t_dec_comp.get());
            in_names.push_back("slot_x");
            in_vals.push_back(t_slot_x.get());
        }

        const char *out_names[] = {"logits", "present_0", "present_1"};
        OrtValue *raw_outs[3] = {};
        OrtStatus *st = api->Run(session, nullptr, in_names.data(), in_vals.data(), in_names.size(), out_names, 3, raw_outs);
        if (!CheckOrtStatus(api, st, err)) return false;

        std::array<UniqueOrtValue, 3> outs = {
            UniqueOrtValue(raw_outs[0], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[1], OrtValueDeleter{api}),
            UniqueOrtValue(raw_outs[2], OrtValueDeleter{api}),
        };

        auto CopyFloat = [&](OrtValue *v, std::vector<float> &dst) -> bool {
            OrtTensorTypeAndShapeInfo *info = nullptr;
            if (!CheckOrtStatus(api, api->GetTensorTypeAndShape(v, &info), err)) return false;
            size_t count = 0;
            OrtStatus *cst = api->GetTensorShapeElementCount(info, &count);
            api->ReleaseTensorTypeAndShapeInfo(info);
            if (!CheckOrtStatus(api, cst, err)) return false;
            float *ptr = nullptr;
            if (!CheckOrtStatus(api, api->GetTensorMutableData(v, reinterpret_cast<void **>(&ptr)), err)) return false;
            dst.assign(ptr, ptr + count);
            return true;
        };

        return CopyFloat(outs[0].get(), out_logits) &&
               CopyFloat(outs[1].get(), out_pk) &&
               CopyFloat(outs[2].get(), out_pv);
    }

    static void GatherBeamPast(int64_t N,
                               int64_t old_N,
                               int64_t new_past_len,
                               const std::vector<int> &sel,
                               const std::vector<float> &src_k,
                               const std::vector<float> &src_v,
                               const std::vector<uint8_t> &src_mask_prev,
                               std::vector<float> &dst_k,
                               std::vector<float> &dst_v,
                               std::vector<uint8_t> &dst_mask) {
        const size_t beam_stride = static_cast<size_t>(kNumHeads) * static_cast<size_t>(new_past_len) * kHeadDim;
        dst_k.resize(static_cast<size_t>(kNumDecoderLayers) * static_cast<size_t>(N) * beam_stride);
        dst_v.resize(dst_k.size());
        for (int layer = 0; layer < kNumDecoderLayers; ++layer) {
            const float *lk = src_k.data() + static_cast<size_t>(layer) * static_cast<size_t>(old_N) * beam_stride;
            const float *lv = src_v.data() + static_cast<size_t>(layer) * static_cast<size_t>(old_N) * beam_stride;
            float *dk = dst_k.data() + static_cast<size_t>(layer) * static_cast<size_t>(N) * beam_stride;
            float *dv = dst_v.data() + static_cast<size_t>(layer) * static_cast<size_t>(N) * beam_stride;
            for (int64_t j = 0; j < N; ++j) {
                size_t src_beam = static_cast<size_t>(sel[static_cast<size_t>(j)]);
                std::memcpy(dk + static_cast<size_t>(j) * beam_stride,
                            lk + src_beam * beam_stride,
                            beam_stride * sizeof(float));
                std::memcpy(dv + static_cast<size_t>(j) * beam_stride,
                            lv + src_beam * beam_stride,
                            beam_stride * sizeof(float));
            }
        }
        const size_t old_mask_len = static_cast<size_t>(new_past_len - 1);
        dst_mask.resize(static_cast<size_t>(N) * static_cast<size_t>(new_past_len));
        for (int64_t j = 0; j < N; ++j) {
            size_t src_beam = static_cast<size_t>(sel[static_cast<size_t>(j)]);
            uint8_t *dm = dst_mask.data() + static_cast<size_t>(j) * static_cast<size_t>(new_past_len);
            std::memcpy(dm, src_mask_prev.data() + src_beam * old_mask_len, old_mask_len);
            dm[old_mask_len] = 1;
        }
    }

    bool LmScore(const std::string &context,
                 const std::vector<std::string> &sentences,
                 std::vector<float> &out_scores,
                 std::string &err) {
        std::vector<int64_t> ctx_ids = tok.Encode(context);
        if (ctx_ids.size() > static_cast<size_t>(kContextTokens)) {
            ctx_ids.erase(ctx_ids.begin(), ctx_ids.end() - kContextTokens);
        }
        std::vector<int64_t> head;
        head.reserve(ctx_ids.size() + 2);
        head.push_back(kBosId);
        head.insert(head.end(), ctx_ids.begin(), ctx_ids.end());
        head.push_back(kEosId);

        CachedContext cached;
        if (!RunContextMode(head, cached, err)) return false;

        std::vector<std::vector<int64_t>> seqs;
        size_t max_len = 0;
        seqs.reserve(sentences.size());
        for (const auto &s : sentences) {
            auto ids = ctok.Encode(s);
            if (ids.size() > max_len) max_len = ids.size();
            seqs.push_back(std::move(ids));
        }

        const int64_t N = static_cast<int64_t>(seqs.size());
        out_scores.assign(static_cast<size_t>(N), 0.0f);
        if (N == 0 || max_len == 0) return true;

        std::vector<float> past_k(static_cast<size_t>(kNumDecoderLayers) * static_cast<size_t>(N) * kNumHeads * 1 * kHeadDim, 0.0f);
        std::vector<float> past_v(past_k.size(), 0.0f);
        std::vector<uint8_t> past_mask(static_cast<size_t>(N), 0);
        int64_t past_len = 1;
        std::vector<int64_t> prev(static_cast<size_t>(N), 0);

        for (size_t step = 0; step < max_len; ++step) {
            std::vector<float> logits, next_k, next_v;
            if (!RunDecoderStep(prev, static_cast<int64_t>(step), past_len, past_k, past_v, past_mask,
                                cached.cross_k_out, cached.cross_v_out, cached.cross_mask_out,
                                cached.cross_len, false, {}, logits, next_k, next_v, err)) {
                return false;
            }
            if (logits.size() < static_cast<size_t>(N) * kVocabSize) {
                err = "Unexpected logits shape in LmScore";
                return false;
            }
            // Undo graph's -1e4 suppression on non-next-word rows so LM scores all tokens.
            for (int64_t b = 0; b < N; ++b) {
                if (step >= seqs[static_cast<size_t>(b)].size()) {
                    prev[static_cast<size_t>(b)] = 0;
                    continue;
                }
                float *row = logits.data() + static_cast<size_t>(b) * kVocabSize;
                float max_lg = -std::numeric_limits<float>::infinity();
                for (size_t t = 0; t < kVocabSize; ++t) {
                    if (row[t] < -5e3f) row[t] += 1e4f;
                    if (row[t] > max_lg) max_lg = row[t];
                }
                double sum_exp = 0.0;
                for (size_t t = 0; t < kVocabSize; ++t) {
                    sum_exp += std::exp(static_cast<double>(row[t] - max_lg));
                }
                double log_norm = static_cast<double>(max_lg) + std::log(sum_exp);
                int64_t target = seqs[static_cast<size_t>(b)][step];
                if (target >= 0 && static_cast<size_t>(target) < kVocabSize) {
                    out_scores[static_cast<size_t>(b)] += static_cast<float>(row[static_cast<size_t>(target)] - log_norm);
                }
                prev[static_cast<size_t>(b)] = target;
            }
            if (step + 1 < max_len) {
                int64_t next_past_len = past_len + 1;
                std::vector<uint8_t> next_mask(static_cast<size_t>(N) * static_cast<size_t>(next_past_len));
                for (int64_t b = 0; b < N; ++b) {
                    uint8_t *dst = next_mask.data() + static_cast<size_t>(b) * static_cast<size_t>(next_past_len);
                    std::memcpy(dst, past_mask.data() + static_cast<size_t>(b) * static_cast<size_t>(past_len),
                                static_cast<size_t>(past_len));
                    dst[past_len] = 1;
                }
                past_k.swap(next_k);
                past_v.swap(next_v);
                past_mask.swap(next_mask);
                past_len = next_past_len;
            }
        }
        return true;
    }
};

namespace {

float LogAddExp(float a, float b) {
    if (a <= -1e8f) return b;
    if (b <= -1e8f) return a;
    float hi = std::max(a, b);
    return hi + std::log1pf(std::expf(-std::fabs(a - b)));
}

void WriteError(char *buf, size_t cap, const std::string &msg) {
    if (!buf || cap == 0) return;
    std::snprintf(buf, cap, "%s", msg.c_str());
}

bool LoadNextWordTable(const std::string &path, fy_context_model::NextWordTable &table, std::string &err) {
    std::string raw;
    if (!ReadFileBytes(path, raw, err)) return false;
    JsonValue root;
    if (!JsonParser(raw).Parse(root, err)) return false;

    table.end_id = root.Get("end") ? root.Get("end")->AsInt64(kEosId) : kEosId;
    table.max_word_tokens = root.Get("max_word_tokens") ? static_cast<int>(root.Get("max_word_tokens")->AsInt64(6)) : 6;
    const JsonValue *tokens = root.Get("tokens");
    table.num_tokens = tokens ? tokens->arr_val.size() : kVocabSize;

    table.zh_allowed.assign(table.num_tokens, 0);
    if (const JsonValue *zh = root.Get("zh")) {
        for (const auto &v : zh->arr_val) {
            int64_t idx = v.AsInt64(-1);
            if (idx >= 0 && static_cast<size_t>(idx) < table.num_tokens) {
                table.zh_allowed[static_cast<size_t>(idx)] = 1;
            }
        }
    }
    table.marks_zh.assign(table.num_tokens, 0);
    table.is_mark.assign(table.num_tokens, 0);
    if (const JsonValue *mzh = root.Get("marks_zh")) {
        for (const auto &v : mzh->arr_val) {
            int64_t idx = v.AsInt64(-1);
            if (idx >= 0 && static_cast<size_t>(idx) < table.num_tokens) {
                table.marks_zh[static_cast<size_t>(idx)] = 1;
                table.is_mark[static_cast<size_t>(idx)] = 1;
            }
        }
    }
    if (const JsonValue *men = root.Get("marks_en")) {
        for (const auto &v : men->arr_val) {
            int64_t idx = v.AsInt64(-1);
            if (idx >= 0 && static_cast<size_t>(idx) < table.num_tokens) {
                table.is_mark[static_cast<size_t>(idx)] = 1;
            }
        }
    }
    if (const JsonValue *tzh = root.Get("text_zh")) {
        table.text_zh.reserve(tzh->arr_val.size());
        for (const auto &v : tzh->arr_val) {
            table.text_zh.push_back(v.AsString());
        }
    }
    if (const JsonValue *czh = root.Get("chars_zh")) {
        table.chars_zh.reserve(czh->arr_val.size());
        for (const auto &v : czh->arr_val) {
            table.chars_zh.push_back(static_cast<int>(v.AsInt64(0)));
        }
    }
    if (table.text_zh.size() != table.num_tokens || table.chars_zh.size() != table.num_tokens) {
        err = "Mismatched token array sizes in next_rows.json";
        return false;
    }
    return true;
}

bool LoadCompVocabTable(const std::string &path,
                        const UnigramTokenizer &ctok,
                        fy_context_model::CompVocabTable &table,
                        std::string &err) {
    std::string raw;
    if (!ReadFileBytes(path, raw, err)) return false;
    JsonValue root;
    if (!JsonParser(raw).Parse(root, err)) return false;

    table.context_prefix = root.Get("context_prefix") ? root.Get("context_prefix")->AsString() : "已输入的上文: ";
    table.max_slots = root.Get("max_slots") ? static_cast<int>(root.Get("max_slots")->AsInt64(24)) : 24;

    if (const JsonValue *units = root.Get("units")) {
        table.unit_names.reserve(units->arr_val.size());
        for (size_t i = 0; i < units->arr_val.size(); ++i) {
            const std::string &u = units->arr_val[i].AsString();
            table.unit_names.push_back(u);
            table.unit_ids[u] = static_cast<int>(i);
        }
    }

    std::unordered_map<std::string, int> char_to_idx;
    if (const JsonValue *chars = root.Get("chars")) {
        table.num_chars = chars->arr_val.size();
        for (size_t i = 0; i < chars->arr_val.size(); ++i) {
            char_to_idx[chars->arr_val[i].AsString()] = static_cast<int>(i);
        }
    }

    auto PopulateReadings = [&](const JsonValue *obj,
                                std::unordered_map<std::string, std::vector<int>> &dst) {
        if (!obj || obj->type != JsonValue::Type::Object) return;
        for (const auto &kv : obj->obj_val) {
            auto cit = char_to_idx.find(kv.first);
            if (cit == char_to_idx.end()) continue;
            for (const auto &syl : kv.second.arr_val) {
                dst[syl.AsString()].push_back(cit->second);
            }
        }
    };
    PopulateReadings(root.Get("readings"), table.py_old);

    table.hant_ok.assign(table.num_chars, 1);
    if (const JsonValue *ml = root.Get("ml")) {
        table.tone_stride = ml->Get("tone_stride") ? ml->Get("tone_stride")->AsInt64(3833) : 3833;
        table.old_chars = ml->Get("old_chars") ? static_cast<int>(ml->Get("old_chars")->AsInt64(6163)) : 6163;
        PopulateReadings(ml->Get("pinyin"), table.py_hant);
        if (const JsonValue *cont = ml->Get("cont")) {
            auto cit = char_to_idx.find(cont->AsString());
            if (cit != char_to_idx.end()) table.hant_ok[static_cast<size_t>(cit->second)] = 0;
        }
        if (const JsonValue *simp_only = ml->Get("simp_only")) {
            for (const auto &c : simp_only->arr_val) {
                auto cit = char_to_idx.find(c.AsString());
                if (cit != char_to_idx.end()) table.hant_ok[static_cast<size_t>(cit->second)] = 0;
            }
        }
    }

    const size_t ntok = ctok.VocabSize();
    table.tok_texts.resize(ntok);
    int max_chars = 1;
    std::vector<std::vector<int>> temp_chars(ntok);
    for (size_t i = 0; i < ntok; ++i) {
        std::string text = ctok.DecodeSingleCandidateToken(i);
        table.tok_texts[i] = text;
        if (text.empty() || static_cast<int64_t>(i) == kEosId) continue;
        auto parts = SplitUTF8Chars(text);
        std::vector<int> indices;
        indices.reserve(parts.size());
        bool ok = !parts.empty();
        for (const auto &ch : parts) {
            auto cit = char_to_idx.find(ch);
            if (cit == char_to_idx.end()) {
                ok = false;
                break;
            }
            indices.push_back(cit->second);
        }
        if (ok) {
            if (static_cast<int>(indices.size()) > max_chars) {
                max_chars = static_cast<int>(indices.size());
            }
            temp_chars[i] = std::move(indices);
        }
    }

    table.max_tok_chars = max_chars;
    table.tok_chars.assign(ntok * static_cast<size_t>(max_chars), -1);
    table.tok_len.assign(ntok, 0);
    for (size_t i = 0; i < ntok; ++i) {
        if (!temp_chars[i].empty()) {
            table.tok_len[i] = static_cast<int>(temp_chars[i].size());
            for (size_t k = 0; k < temp_chars[i].size(); ++k) {
                table.tok_chars[i * static_cast<size_t>(max_chars) + k] = temp_chars[i][k];
            }
        }
    }
    return true;
}

}  // namespace

extern "C" {

fy_context_model *fy_context_model_create(const char *model_dir,
                                          const char *ort_lib_path,
                                          int intra_threads,
                                          char *err_buf,
                                          size_t err_cap) {
    if (!model_dir || !ort_lib_path) {
        WriteError(err_buf, err_cap, "Invalid model_dir or ort_lib_path");
        return nullptr;
    }

    auto ctx = std::make_unique<fy_context_model>();
    ctx->ort_handle = dlopen(ort_lib_path, RTLD_NOW | RTLD_LOCAL);
    if (!ctx->ort_handle) {
        const char *dl_err = dlerror();
        WriteError(err_buf, err_cap, std::string("dlopen failed: ") + (dl_err ? dl_err : "unknown"));
        return nullptr;
    }

    using GetApiBaseFn = const OrtApiBase *(*)();
    auto get_api_base = reinterpret_cast<GetApiBaseFn>(dlsym(ctx->ort_handle, "OrtGetApiBase"));
    if (!get_api_base) {
        WriteError(err_buf, err_cap, "Missing OrtGetApiBase symbol");
        return nullptr;
    }
    const OrtApiBase *api_base = get_api_base();
    ctx->api = api_base ? api_base->GetApi(ORT_API_VERSION) : nullptr;
    if (!ctx->api) {
        WriteError(err_buf, err_cap, "Unable to obtain ONNX Runtime API");
        return nullptr;
    }

    std::string dir(model_dir);
    if (!dir.empty() && dir.back() != '/') dir.push_back('/');

    std::string err;
    if (!ctx->tok.Load(dir + "tokenizer.json", err) ||
        !ctx->ctok.Load(dir + "tokenizer.candidates.json", err) ||
        !LoadNextWordTable(dir + "next_rows.json", ctx->next_table, err) ||
        !LoadCompVocabTable(dir + "unified_vocab.json", ctx->ctok, ctx->comp_table, err)) {
        WriteError(err_buf, err_cap, err);
        return nullptr;
    }

    if (!CheckOrtStatus(ctx->api, ctx->api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "WindWhisperContext", &ctx->env), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->CreateSessionOptions(&ctx->opts), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->SetIntraOpNumThreads(ctx->opts, std::max(1, intra_threads)), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->SetInterOpNumThreads(ctx->opts, 1), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->AddSessionConfigEntry(ctx->opts, "session.intra_op.allow_spinning", "0"), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->AddSessionConfigEntry(ctx->opts, "session.inter_op.allow_spinning", "0"), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->SetSessionLogSeverityLevel(ctx->opts, 3), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->SetSessionGraphOptimizationLevel(ctx->opts, ORT_ENABLE_ALL), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->CreateSession(ctx->env, (dir + "laya.mini.w4.onnx").c_str(), ctx->opts, &ctx->session), err) ||
        !CheckOrtStatus(ctx->api, ctx->api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &ctx->cpu_mem), err)) {
        WriteError(err_buf, err_cap, err);
        return nullptr;
    }

    return ctx.release();
}

void fy_context_model_destroy(fy_context_model *model) {
    delete model;
}

void fy_context_model_cancel(fy_context_model *model) {
    if (model) {
        model->cancel_epoch.fetch_add(1, std::memory_order_release);
    }
}

int fy_context_model_choose(fy_context_model *model,
                            const char *context_utf8,
                            const char *const *syllables,
                            size_t syllable_count,
                            const char *const *candidates,
                            size_t candidate_count,
                            int traditional,
                            float *out_scores) {
    if (!model || !candidates || !out_scores || candidate_count == 0) return -1;
    std::lock_guard<std::mutex> lock(model->mu);

    std::string context = context_utf8 ? context_utf8 : "";
    std::vector<int64_t> ctx_ids = model->tok.Encode(context);
    if (ctx_ids.size() > static_cast<size_t>(kContextTokens)) {
        ctx_ids.erase(ctx_ids.begin(), ctx_ids.end() - kContextTokens);
    }
    std::vector<int64_t> tag_ids = traditional ? model->tok.Encode("<zh-Hant>") : std::vector<int64_t>{};

    std::vector<int64_t> head;
    head.reserve(2 + tag_ids.size() + ctx_ids.size());
    head.push_back(kBosId);
    head.insert(head.end(), tag_ids.begin(), tag_ids.end());
    head.insert(head.end(), ctx_ids.begin(), ctx_ids.end());
    head.push_back(kEosId);

    fy_context_model::CachedContext cached;
    std::string err;
    if (!model->RunContextMode(head, cached, err)) return -2;

    std::vector<int64_t> ids;
    std::vector<int64_t> units;
    const size_t used_syllables = std::min(syllable_count, static_cast<size_t>(model->comp_table.max_slots));
    for (size_t i = 0; i < used_syllables; ++i) {
        std::string s = (syllables && syllables[i]) ? syllables[i] : "";
        int uid = 0;
        if (!s.empty()) {
            auto fit = model->comp_table.unit_ids.find("f:" + s);
            if (fit != model->comp_table.unit_ids.end()) {
                uid = fit->second;
            } else {
                auto pit = model->comp_table.unit_ids.find("p:" + s);
                if (pit != model->comp_table.unit_ids.end()) uid = pit->second;
            }
        }
        ids.push_back(kMaskId);
        units.push_back(uid);
    }
    ids.push_back(kEosId);

    std::vector<int64_t> markers;
    markers.reserve(candidate_count);
    for (size_t i = 0; i < candidate_count; ++i) {
        markers.push_back(static_cast<int64_t>(ids.size()));
        std::string cand = candidates[i] ? candidates[i] : "";
        auto cids = model->ctok.Encode(cand);
        if (cids.empty()) {
            ids.push_back(kUnkId);
        } else {
            if (cids.size() > 16) cids.resize(16);
            ids.insert(ids.end(), cids.begin(), cids.end());
        }
    }
    ids.push_back(kEosId);
    units.resize(ids.size(), 0);

    const int64_t L = static_cast<int64_t>(ids.size());
    const int64_t head_len = static_cast<int64_t>(head.size());
    std::vector<uint8_t> past_mask(static_cast<size_t>(head_len), 1);
    std::vector<int64_t> ctx_tail = {cached.ctx_tail[0], cached.ctx_tail[1]};
    uint8_t is_step_val = 0;

    UniqueOrtValue t_is_step = MakeScalarBoolFromRef(model->api, model->cpu_mem, is_step_val, err);
    UniqueOrtValue t_ids = MakeTensor(model->api, model->cpu_mem, ids, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    UniqueOrtValue t_units = MakeTensor(model->api, model->cpu_mem, units, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    UniqueOrtValue t_pek = MakeTensor(model->api, model->cpu_mem, cached.present_0, {kNumEncCacheLayers, 1, kNumHeads, head_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
    UniqueOrtValue t_pev = MakeTensor(model->api, model->cpu_mem, cached.present_1, {kNumEncCacheLayers, 1, kNumHeads, head_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
    UniqueOrtValue t_pck = MakeTensor(model->api, model->cpu_mem, cached.present_2, {1, 1, kNumHeads, head_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
    UniqueOrtValue t_pcv = MakeTensor(model->api, model->cpu_mem, cached.present_3, {1, 1, kNumHeads, head_len, kHeadDim}, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, err);
    UniqueOrtValue t_pmask = MakeTensor(model->api, model->cpu_mem, past_mask, {1, head_len}, ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL, err);
    UniqueOrtValue t_mpos = MakeTensor(model->api, model->cpu_mem, markers, {1, static_cast<int64_t>(markers.size())}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    UniqueOrtValue t_tail = MakeTensor(model->api, model->cpu_mem, ctx_tail, {1, 2}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    if (!t_is_step || !t_ids || !t_units || !t_pek || !t_pev || !t_pck || !t_pcv ||
        !t_pmask || !t_mpos || !t_tail) {
        return -3;
    }

    const char *in_names[] = {
        "is_step", "input_ids", "unit_ids", "past_enc_k", "past_enc_v",
        "past_choice_k", "past_choice_v", "past_mask", "marker_pos", "ctx_tail"
    };
    const OrtValue *in_vals[] = {
        t_is_step.get(), t_ids.get(), t_units.get(), t_pek.get(), t_pev.get(),
        t_pck.get(), t_pcv.get(), t_pmask.get(), t_mpos.get(), t_tail.get()
    };
    const char *out_names[] = {"logits"};
    OrtValue *raw_logits = nullptr;
    OrtStatus *st = model->api->Run(model->session, nullptr, in_names, in_vals, 10, out_names, 1, &raw_logits);
    if (!CheckOrtStatus(model->api, st, err)) return -4;
    UniqueOrtValue logits_val(raw_logits, OrtValueDeleter{model->api});

    OrtTensorTypeAndShapeInfo *out_info = nullptr;
    if (!CheckOrtStatus(model->api, model->api->GetTensorTypeAndShape(logits_val.get(), &out_info), err)) {
        return -5;
    }
    size_t out_elem_count = 0;
    OrtStatus *cnt_st = model->api->GetTensorShapeElementCount(out_info, &out_elem_count);
    model->api->ReleaseTensorTypeAndShapeInfo(out_info);
    if (!CheckOrtStatus(model->api, cnt_st, err) || out_elem_count < candidate_count) {
        return -5;
    }
    float *ptr = nullptr;
    if (!CheckOrtStatus(model->api, model->api->GetTensorMutableData(logits_val.get(), reinterpret_cast<void **>(&ptr)), err) ||
        !ptr) {
        return -5;
    }
    std::memcpy(out_scores, ptr, candidate_count * sizeof(float));
    return 0;
}

int fy_context_model_next_words(fy_context_model *model,
                                const char *left_utf8,
                                const char *right_utf8,
                                int max_results,
                                int beam_size,
                                int min_chars,
                                int include_marks,
                                char **out_words,
                                float *out_log_probs,
                                size_t *out_count) {
    if (!model || !out_words || !out_log_probs || !out_count || max_results <= 0) return -1;
    *out_count = 0;
    const uint64_t entry_epoch = model->cancel_epoch.load(std::memory_order_acquire);
    std::lock_guard<std::mutex> lock(model->mu);
    if (model->cancel_epoch.load(std::memory_order_acquire) != entry_epoch) return -10;

    const std::string left = left_utf8 ? left_utf8 : "";
    const std::string right = right_utf8 ? right_utf8 : "";
    std::vector<int64_t> left_ids = model->tok.Encode(left);
    std::vector<int64_t> head;
    head.push_back(kBosId);
    if (right.empty()) {
        size_t keep = std::min(left_ids.size(), static_cast<size_t>(kContextTokens));
        head.insert(head.end(), left_ids.end() - static_cast<std::ptrdiff_t>(keep), left_ids.end());
    } else {
        std::vector<int64_t> right_ids = model->tok.Encode(right);
        if (right_ids.size() > static_cast<size_t>(kContextTokens)) {
            right_ids.resize(static_cast<size_t>(kContextTokens));
        }
        size_t max_left = (kContextTokens > 1 + static_cast<int>(right_ids.size()))
                              ? static_cast<size_t>(kContextTokens - 1 - static_cast<int>(right_ids.size()))
                              : 0;
        size_t keep = std::min(left_ids.size(), max_left);
        head.insert(head.end(), left_ids.end() - static_cast<std::ptrdiff_t>(keep), left_ids.end());
        head.push_back(kMaskId);
        head.insert(head.end(), right_ids.begin(), right_ids.end());
    }
    head.push_back(kEosId);

    fy_context_model::CachedContext cached;
    std::string err;
    if (!model->RunContextMode(head, cached, err)) return -2;

    const auto &nt = model->next_table;
    const size_t ntok = nt.num_tokens;
    const int k = max_results;
    const int beam = std::max(1, std::min(beam_size, 32));

    struct Beam {
        float score = 0.0f;
        std::vector<int64_t> seq;
        int parent = 0;
    };
    std::vector<Beam> beams = {{0.0f, {}, 0}};
    std::unordered_map<std::string, float> done;
    std::vector<float> cache_k, cache_v;
    std::vector<uint8_t> cache_mask;

    for (int step = 0; step <= nt.max_word_tokens; ++step) {
        if (model->cancel_epoch.load(std::memory_order_acquire) != entry_epoch) return -10;
        if (beams.empty()) break;
        const int64_t N = static_cast<int64_t>(beams.size());
        std::vector<float> past_k, past_v;
        std::vector<uint8_t> past_mask;
        int64_t past_len = 0;
        if (step == 0) {
            past_len = 1;
            past_k.assign(static_cast<size_t>(kNumDecoderLayers) * static_cast<size_t>(N) * kNumHeads * 1 * kHeadDim, 0.0f);
            past_v.assign(past_k.size(), 0.0f);
            past_mask.assign(static_cast<size_t>(N), 0);
        } else {
            past_len = static_cast<int64_t>(step + 1);
            std::vector<int> sel(beams.size());
            for (size_t i = 0; i < beams.size(); ++i) sel[i] = beams[i].parent;
            fy_context_model::GatherBeamPast(
                N, static_cast<int64_t>(cache_mask.size() / static_cast<size_t>(step)),
                past_len, sel, cache_k, cache_v, cache_mask, past_k, past_v, past_mask);
        }

        std::vector<int64_t> prev(beams.size(), 0);
        for (size_t i = 0; i < beams.size(); ++i) {
            if (!beams[i].seq.empty()) prev[i] = beams[i].seq.back();
        }

        std::vector<float> logits, next_k, next_v;
        if (!model->RunDecoderStep(prev, step, past_len, past_k, past_v, past_mask,
                                   cached.cross_k_out, cached.cross_v_out, cached.cross_mask_out,
                                   cached.cross_len, false, {}, logits, next_k, next_v, err) ||
            logits.size() < beams.size() * ntok) {
            return -3;
        }
        cache_k.swap(next_k);
        cache_v.swap(next_v);
        cache_mask.swap(past_mask);

        std::vector<Beam> nxt;
        for (size_t j = 0; j < beams.size(); ++j) {
            float *row = logits.data() + j * ntok;
            const bool is_mark_beam = (include_marks && !beams[j].seq.empty() &&
                                       nt.is_mark[static_cast<size_t>(beams[j].seq[0])]);
            float max_x = -1e9f;
            for (size_t t = 0; t < ntok; ++t) {
                bool allowed = false;
                if (step == nt.max_word_tokens) {
                    allowed = (static_cast<int64_t>(t) == nt.end_id);
                } else if (is_mark_beam) {
                    allowed = (static_cast<int64_t>(t) == nt.end_id);
                } else {
                    allowed = nt.zh_allowed[t] || (include_marks && step == 0 && nt.marks_zh[t]);
                    if (step == 0 && static_cast<int64_t>(t) == nt.end_id) allowed = false;
                    if (step > 0 && include_marks && nt.is_mark[t]) allowed = false;
                }
                if (!allowed) {
                    row[t] = -1e9f;
                } else if (row[t] > max_x) {
                    max_x = row[t];
                }
            }
            if (max_x <= -1e8f) continue;

            double sum_exp = 0.0;
            for (size_t t = 0; t < ntok; ++t) {
                if (row[t] > -1e8f) sum_exp += std::exp(static_cast<double>(row[t] - max_x));
            }
            const float log_norm = max_x + static_cast<float>(std::log(sum_exp));

            // Select top `beam` tokens in this row without full O(V log V) sort.
            std::vector<std::pair<float, size_t>> cand;
            cand.reserve(256);
            for (size_t t = 0; t < ntok; ++t) {
                if (row[t] > -1e8f) cand.emplace_back(row[t] - log_norm, t);
            }
            size_t take = std::min(static_cast<size_t>(beam), cand.size());
            std::partial_sort(cand.begin(), cand.begin() + static_cast<std::ptrdiff_t>(take), cand.end(),
                              [](const auto &a, const auto &b) {
                                  if (a.first != b.first) return a.first > b.first;
                                  return a.second < b.second;
                              });

            for (size_t ti = 0; ti < take; ++ti) {
                float lp = cand[ti].first;
                size_t tok_id = cand[ti].second;
                if (lp < -1e8f) continue;
                if (static_cast<int64_t>(tok_id) == nt.end_id) {
                    int total_chars = 0;
                    for (int64_t t : beams[j].seq) total_chars += nt.chars_zh[static_cast<size_t>(t)];
                    if (total_chars >= min_chars) {
                        std::string word;
                        for (int64_t t : beams[j].seq) word += nt.text_zh[static_cast<size_t>(t)];
                        size_t ltrim = word.find_first_not_of(" \t\r\n");
                        size_t rtrim = word.find_last_not_of(" \t\r\n");
                        word = (ltrim == std::string::npos) ? "" : word.substr(ltrim, rtrim - ltrim + 1);
                        if (!word.empty()) {
                            auto it = done.find(word);
                            float combined = beams[j].score + lp;
                            done[word] = (it == done.end()) ? combined : LogAddExp(it->second, combined);
                        }
                    }
                } else {
                    Beam b;
                    b.score = beams[j].score + lp;
                    b.seq = beams[j].seq;
                    b.seq.push_back(static_cast<int64_t>(tok_id));
                    b.parent = static_cast<int>(j);
                    nxt.push_back(std::move(b));
                }
            }
        }

        std::sort(nxt.begin(), nxt.end(), [](const Beam &a, const Beam &b) {
            return a.score > b.score;
        });
        if (nxt.size() > static_cast<size_t>(beam)) nxt.resize(static_cast<size_t>(beam));
        beams.swap(nxt);

        if (done.size() >= static_cast<size_t>(k)) {
            std::vector<float> best_scores;
            best_scores.reserve(done.size());
            for (const auto &kv : done) best_scores.push_back(kv.second);
            std::partial_sort(best_scores.begin(),
                              best_scores.begin() + static_cast<std::ptrdiff_t>(k),
                              best_scores.end(),
                              std::greater<float>());
            if (beams.empty() || beams[0].score < best_scores[static_cast<size_t>(k - 1)]) {
                break;
            }
        }
    }

    std::vector<std::pair<std::string, float>> ranked(done.begin(), done.end());
    std::sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) {
        if (a.second != b.second) return a.second > b.second;
        return a.first < b.first;
    });
    size_t count = std::min(ranked.size(), static_cast<size_t>(k));
    for (size_t i = 0; i < count; ++i) {
        out_words[i] = strdup(ranked[i].first.c_str());
        out_log_probs[i] = ranked[i].second;
    }
    *out_count = count;
    return 0;
}

int fy_context_model_compose(fy_context_model *model,
                             const char *context_utf8,
                             const char *const *unit_specs,
                             size_t unit_count,
                             int traditional,
                             int max_results,
                             int beam_size,
                             char **out_sentences,
                             float *out_scores,
                             size_t *out_count) {
    if (!model || !unit_specs || unit_count == 0 || !out_sentences || !out_scores || !out_count ||
        max_results <= 0) {
        return -1;
    }
    *out_count = 0;
    const uint64_t entry_epoch = model->cancel_epoch.load(std::memory_order_acquire);
    std::lock_guard<std::mutex> lock(model->mu);
    if (model->cancel_epoch.load(std::memory_order_acquire) != entry_epoch) return -10;

    const std::string context = context_utf8 ? context_utf8 : "";
    auto &ct = model->comp_table;
    std::vector<int64_t> prefix_ids = model->tok.Encode(ct.context_prefix);
    std::vector<int64_t> ctx_ids = model->tok.Encode(ct.context_prefix + context);
    if (ctx_ids.size() > static_cast<size_t>(kComposeContextTokens)) {
        size_t tail_keep = static_cast<size_t>(kComposeContextTokens) - std::min(prefix_ids.size(), static_cast<size_t>(kComposeContextTokens));
        std::vector<int64_t> trimmed = prefix_ids;
        trimmed.insert(trimmed.end(), ctx_ids.end() - static_cast<std::ptrdiff_t>(tail_keep), ctx_ids.end());
        ctx_ids.swap(trimmed);
    }

    std::vector<int64_t> tag_ids = traditional ? model->tok.Encode("<zh-Hant>") : std::vector<int64_t>{};
    std::vector<int64_t> ids;
    ids.push_back(kBosId);
    ids.insert(ids.end(), tag_ids.begin(), tag_ids.end());
    ids.insert(ids.end(), ctx_ids.begin(), ctx_ids.end());
    ids.push_back(kEosId);

    std::vector<int64_t> uids(ids.size(), 0);
    std::vector<int> slots;
    std::vector<int> plain;
    const size_t used_units = std::min(unit_count, static_cast<size_t>(ct.max_slots));
    for (size_t i = 0; i < used_units; ++i) {
        std::string spec = unit_specs[i] ? unit_specs[i] : "";
        auto it = ct.unit_ids.find(spec);
        int u = (it != ct.unit_ids.end()) ? it->second : 0;
        if (u == 0) return -2;
        slots.push_back(static_cast<int>(ids.size()));
        ids.push_back(kMaskId);
        plain.push_back(u);
        uids.push_back(u);
    }
    ids.push_back(kEosId);
    uids.push_back(0);

    std::string err;
    uint8_t is_step_val = 0;
    uint8_t is_compose_val = 1;
    const int64_t L = static_cast<int64_t>(ids.size());
    UniqueOrtValue t_is_step = MakeScalarBoolFromRef(model->api, model->cpu_mem, is_step_val, err);
    UniqueOrtValue t_is_comp = MakeScalarBoolFromRef(model->api, model->cpu_mem, is_compose_val, err);
    UniqueOrtValue t_ids = MakeTensor(model->api, model->cpu_mem, ids, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    UniqueOrtValue t_units = MakeTensor(model->api, model->cpu_mem, uids, {1, L}, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, err);
    if (!t_is_step || !t_is_comp || !t_ids || !t_units) return -3;

    const char *in_names[] = {"is_step", "is_compose", "input_ids", "unit_ids"};
    const OrtValue *in_vals[] = {t_is_step.get(), t_is_comp.get(), t_ids.get(), t_units.get()};
    const char *out_names[] = {"cross_k_out", "cross_v_out", "cross_mask_out", "slot_states"};
    OrtValue *raw_outs[4] = {};
    OrtStatus *st = model->api->Run(model->session, nullptr, in_names, in_vals, 4, out_names, 4, raw_outs);
    if (!CheckOrtStatus(model->api, st, err)) return -4;

    std::array<UniqueOrtValue, 4> enc_outs = {
        UniqueOrtValue(raw_outs[0], OrtValueDeleter{model->api}),
        UniqueOrtValue(raw_outs[1], OrtValueDeleter{model->api}),
        UniqueOrtValue(raw_outs[2], OrtValueDeleter{model->api}),
        UniqueOrtValue(raw_outs[3], OrtValueDeleter{model->api}),
    };

    auto ReadFloatVec = [&](OrtValue *v, std::vector<float> &dst) -> bool {
        OrtTensorTypeAndShapeInfo *info = nullptr;
        if (!CheckOrtStatus(model->api, model->api->GetTensorTypeAndShape(v, &info), err)) return false;
        size_t cnt = 0;
        OrtStatus *cst = model->api->GetTensorShapeElementCount(info, &cnt);
        model->api->ReleaseTensorTypeAndShapeInfo(info);
        if (!CheckOrtStatus(model->api, cst, err)) return false;
        float *ptr = nullptr;
        if (!CheckOrtStatus(model->api, model->api->GetTensorMutableData(v, reinterpret_cast<void **>(&ptr)), err)) return false;
        dst.assign(ptr, ptr + cnt);
        return true;
    };

    std::vector<float> ck, cv, slot_states;
    if (!ReadFloatVec(enc_outs[0].get(), ck) ||
        !ReadFloatVec(enc_outs[1].get(), cv) ||
        !ReadFloatVec(enc_outs[3].get(), slot_states) ||
        slot_states.size() < static_cast<size_t>(L) * kHiddenDim) {
        return -5;
    }

    OrtTensorTypeAndShapeInfo *minfo = nullptr;
    if (!CheckOrtStatus(model->api, model->api->GetTensorTypeAndShape(enc_outs[2].get(), &minfo), err)) return -5;
    size_t mcnt = 0;
    OrtStatus *mcst = model->api->GetTensorShapeElementCount(minfo, &mcnt);
    model->api->ReleaseTensorTypeAndShapeInfo(minfo);
    if (!CheckOrtStatus(model->api, mcst, err)) return -5;
    uint8_t *mptr = nullptr;
    if (!CheckOrtStatus(model->api, model->api->GetTensorMutableData(enc_outs[2].get(), reinterpret_cast<void **>(&mptr)), err)) return -5;
    std::vector<uint8_t> cm(mptr, mptr + mcnt);
    const int64_t cross_len = static_cast<int64_t>(mcnt);

    const int n = static_cast<int>(slots.size());
    const int last_slot = static_cast<int>(L - 1);
    const int lang_idx = traditional ? 1 : 0;
    std::vector<const std::vector<uint8_t> *> slot_masks(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
        slot_masks[static_cast<size_t>(i)] = &ct.MaskRow(lang_idx, plain[static_cast<size_t>(i)]);
    }

    const int beam = std::max(1, std::min(beam_size, 16));
    const int k = std::max(max_results, 8);
    struct CompBeam {
        float score = 0.0f;
        std::vector<int64_t> seq;
        int off = 0;
        int parent = 0;
    };
    std::vector<CompBeam> beams = {{0.0f, {}, 0, 0}};
    std::unordered_map<std::string, float> done;
    std::vector<float> cache_k, cache_v;
    std::vector<uint8_t> cache_mask;

    const size_t ntok = model->ctok.VocabSize();
    const int max_chars = ct.max_tok_chars;

    for (int step = 0; step < kComposeMaxPositions; ++step) {
        if (model->cancel_epoch.load(std::memory_order_acquire) != entry_epoch) return -10;
        if (beams.empty()) break;
        const int64_t N = static_cast<int64_t>(beams.size());
        std::vector<float> past_k, past_v;
        std::vector<uint8_t> past_mask;
        int64_t past_len = step + 1;
        if (step == 0) {
            past_k.assign(static_cast<size_t>(kNumDecoderLayers) * static_cast<size_t>(N) * kNumHeads * 1 * kHeadDim, 0.0f);
            past_v.assign(past_k.size(), 0.0f);
            past_mask.assign(static_cast<size_t>(N), 0);
        } else {
            std::vector<int> sel(beams.size());
            for (size_t i = 0; i < beams.size(); ++i) sel[i] = beams[i].parent;
            fy_context_model::GatherBeamPast(
                N, static_cast<int64_t>(cache_mask.size() / static_cast<size_t>(step)),
                past_len, sel, cache_k, cache_v, cache_mask, past_k, past_v, past_mask);
        }

        std::vector<int64_t> prev(beams.size(), 0);
        std::vector<float> slot_x(static_cast<size_t>(N) * kHiddenDim);
        for (size_t j = 0; j < beams.size(); ++j) {
            if (!beams[j].seq.empty()) prev[j] = beams[j].seq.back();
            int off = beams[j].off;
            int ptr = (off < n) ? slots[static_cast<size_t>(off)] : last_slot;
            std::memcpy(slot_x.data() + j * kHiddenDim,
                        slot_states.data() + static_cast<size_t>(ptr) * kHiddenDim,
                        kHiddenDim * sizeof(float));
        }

        std::vector<float> logits, next_k, next_v;
        if (!model->RunDecoderStep(prev, step, past_len, past_k, past_v, past_mask,
                                   ck, cv, cm, cross_len, true, slot_x, logits, next_k, next_v, err) ||
            logits.size() < beams.size() * ntok) {
            return -6;
        }
        cache_k.swap(next_k);
        cache_v.swap(next_v);
        cache_mask.swap(past_mask);

        std::vector<CompBeam> nxt;
        for (size_t j = 0; j < beams.size(); ++j) {
            float *row = logits.data() + j * ntok;
            const int off = beams[j].off;
            const int left = n - off;

            float max_lg = -std::numeric_limits<float>::infinity();
            for (size_t t = 0; t < ntok; ++t) {
                if (row[t] > max_lg) max_lg = row[t];
            }
            double sum_exp = 0.0;
            for (size_t t = 0; t < ntok; ++t) {
                sum_exp += std::exp(static_cast<double>(row[t] - max_lg));
            }
            const float log_norm = max_lg + static_cast<float>(std::log(sum_exp));

            std::vector<std::pair<float, size_t>> cand;
            cand.reserve(128);
            if (left == 0) {
                float lp_eos = row[static_cast<size_t>(kEosId)] - log_norm;
                cand.emplace_back(lp_eos, static_cast<size_t>(kEosId));
            } else {
                for (size_t t = 0; t < ntok; ++t) {
                    int tl = ct.tok_len[t];
                    if (tl <= 0 || tl > left || row[t] <= -5e3f) continue;
                    bool ok = true;
                    const size_t base_idx = t * static_cast<size_t>(max_chars);
                    for (int ci = 0; ci < tl; ++ci) {
                        int ch_idx = ct.tok_chars[base_idx + static_cast<size_t>(ci)];
                        const auto &mask_row = *slot_masks[static_cast<size_t>(off + ci)];
                        if (ch_idx < 0 || !mask_row[static_cast<size_t>(ch_idx)]) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok) cand.emplace_back(row[t] - log_norm, t);
                }
            }

            size_t take = std::min(static_cast<size_t>(beam), cand.size());
            std::partial_sort(cand.begin(), cand.begin() + static_cast<std::ptrdiff_t>(take), cand.end(),
                              [](const auto &a, const auto &b) {
                                  if (a.first != b.first) return a.first > b.first;
                                  return a.second < b.second;
                              });
            for (size_t ti = 0; ti < take; ++ti) {
                float lp = cand[ti].first;
                size_t t = cand[ti].second;
                if (lp < -1e8f) continue;
                if (static_cast<int64_t>(t) == kEosId) {
                    std::string sentence;
                    for (int64_t tid : beams[j].seq) sentence += ct.tok_texts[static_cast<size_t>(tid)];
                    if (!sentence.empty()) {
                        auto it = done.find(sentence);
                        float combined = beams[j].score + lp;
                        done[sentence] = (it == done.end()) ? combined : LogAddExp(it->second, combined);
                    }
                } else if (step < kComposeMaxPositions - 1) {
                    CompBeam nb;
                    nb.score = beams[j].score + lp;
                    nb.seq = beams[j].seq;
                    nb.seq.push_back(static_cast<int64_t>(t));
                    nb.off = off + ct.tok_len[t];
                    nb.parent = static_cast<int>(j);
                    nxt.push_back(std::move(nb));
                }
            }
        }

        std::sort(nxt.begin(), nxt.end(), [](const CompBeam &a, const CompBeam &b) {
            return a.score > b.score;
        });
        if (nxt.size() > static_cast<size_t>(beam)) nxt.resize(static_cast<size_t>(beam));
        beams.swap(nxt);

        if (done.size() >= static_cast<size_t>(k)) {
            std::vector<float> best_scores;
            best_scores.reserve(done.size());
            for (const auto &kv : done) best_scores.push_back(kv.second);
            std::partial_sort(best_scores.begin(),
                              best_scores.begin() + static_cast<std::ptrdiff_t>(k),
                              best_scores.end(),
                              std::greater<float>());
            if (beams.empty() || beams[0].score < best_scores[static_cast<size_t>(k - 1)]) {
                break;
            }
        }
    }

    std::vector<std::pair<std::string, float>> ranked(done.begin(), done.end());
    std::sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) {
        if (a.second != b.second) return a.second > b.second;
        return a.first < b.first;
    });
    if (ranked.size() > static_cast<size_t>(k)) ranked.resize(static_cast<size_t>(k));

    // Language model re-ranking (compose_lm).
    if (ranked.size() >= 2) {
        std::vector<std::string> sents;
        sents.reserve(ranked.size());
        for (const auto &item : ranked) sents.push_back(item.first);
        std::vector<float> lm_scores;
        if (model->LmScore(context, sents, lm_scores, err) && lm_scores.size() == ranked.size()) {
            const float lm_weight = traditional ? 0.5f : 1.0f;
            for (size_t i = 0; i < ranked.size(); ++i) {
                ranked[i].second += lm_weight * lm_scores[i];
            }
            std::sort(ranked.begin(), ranked.end(), [](const auto &a, const auto &b) {
                if (a.second != b.second) return a.second > b.second;
                return a.first < b.first;
            });
        }
    }

    size_t count = std::min(ranked.size(), static_cast<size_t>(max_results));
    for (size_t i = 0; i < count; ++i) {
        out_sentences[i] = strdup(ranked[i].first.c_str());
        out_scores[i] = ranked[i].second;
    }
    *out_count = count;
    return 0;
}

void fy_context_model_free_strings(char **strings, size_t count) {
    if (!strings) return;
    for (size_t i = 0; i < count; ++i) {
        std::free(strings[i]);
        strings[i] = nullptr;
    }
}

}  // extern "C"

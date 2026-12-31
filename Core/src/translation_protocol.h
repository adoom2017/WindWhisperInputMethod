#pragma once

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace windwhisper {

enum class TranslationProvider {
    None = 0,
    OpenAI = 1,
    DeepL = 2,
};

struct ParsedHttpUrl {
    bool is_https = false;
    std::string scheme;
    std::string host;
    uint16_t port = 0;
    std::string path_and_query;
};

struct TranslationHttpRequest {
    bool valid = false;
    ParsedHttpUrl url;
    std::string url_string;
    std::vector<std::pair<std::string, std::string>> headers;
    std::string body_json;
    std::string error;
};

namespace detail {

inline std::string TrimCopy(std::string_view sv) {
    size_t b = 0;
    size_t e = sv.size();
    while (b < e && (sv[b] == ' ' || sv[b] == '\t' || sv[b] == '\r' || sv[b] == '\n')) ++b;
    while (e > b && (sv[e - 1] == ' ' || sv[e - 1] == '\t' || sv[e - 1] == '\r' || sv[e - 1] == '\n')) --e;
    return std::string(sv.substr(b, e - b));
}

inline std::string LowerAsciiCopy(std::string_view sv) {
    std::string out(sv);
    for (char &c : out) {
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    }
    return out;
}

inline std::string UpperAsciiCopy(std::string_view sv) {
    std::string out(sv);
    for (char &c : out) {
        if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
    }
    return out;
}

inline std::string EscapeJsonString(std::string_view input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (unsigned char c : input) {
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20) {
                char buf[8];
                std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                out += buf;
            } else {
                out.push_back(static_cast<char>(c));
            }
            break;
        }
    }
    return out;
}

inline void AppendUtf8(uint32_t cp, std::string &out) {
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

inline bool ParseJsonStringAt(std::string_view json, size_t quote_pos, std::string &out, size_t &next_pos) {
    if (quote_pos >= json.size() || json[quote_pos] != '"') return false;
    out.clear();
    size_t i = quote_pos + 1;
    while (i < json.size()) {
        char c = json[i++];
        if (c == '"') {
            next_pos = i;
            return true;
        }
        if (c == '\\') {
            if (i >= json.size()) return false;
            char esc = json[i++];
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
                if (i + 4 > json.size()) return false;
                auto hex4 = [&](size_t pos, uint32_t &val) -> bool {
                    uint32_t v = 0;
                    for (int k = 0; k < 4; ++k) {
                        char h = json[pos + k];
                        v <<= 4;
                        if (h >= '0' && h <= '9') v |= static_cast<uint32_t>(h - '0');
                        else if (h >= 'a' && h <= 'f') v |= static_cast<uint32_t>(h - 'a' + 10);
                        else if (h >= 'A' && h <= 'F') v |= static_cast<uint32_t>(h - 'A' + 10);
                        else return false;
                    }
                    val = v;
                    return true;
                };
                uint32_t cp = 0;
                if (!hex4(i, cp)) return false;
                i += 4;
                if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= json.size() &&
                    json[i] == '\\' && json[i + 1] == 'u') {
                    uint32_t low = 0;
                    if (hex4(i + 2, low) && low >= 0xDC00 && low <= 0xDFFF) {
                        cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                        i += 6;
                    }
                }
                AppendUtf8(cp, out);
                break;
            }
            default:
                out.push_back(esc);
                break;
            }
        } else {
            out.push_back(c);
        }
    }
    return false;
}

inline size_t SkipJsonWhitespace(std::string_view json, size_t pos) {
    while (pos < json.size() &&
           (json[pos] == ' ' || json[pos] == '\t' || json[pos] == '\r' || json[pos] == '\n')) {
        ++pos;
    }
    return pos;
}

inline size_t SkipJsonValue(std::string_view json, size_t pos) {
    pos = SkipJsonWhitespace(json, pos);
    if (pos >= json.size()) return json.size();
    char c = json[pos];
    if (c == '"') {
        std::string ignored;
        size_t next = pos + 1;
        return ParseJsonStringAt(json, pos, ignored, next) ? next : json.size();
    }
    if (c == '{' || c == '[') {
        int depth = 0;
        bool in_str = false;
        while (pos < json.size()) {
            char ch = json[pos++];
            if (in_str) {
                if (ch == '\\' && pos < json.size()) ++pos;
                else if (ch == '"') in_str = false;
            } else {
                if (ch == '"') in_str = true;
                else if (ch == '{' || ch == '[') ++depth;
                else if (ch == '}' || ch == ']') {
                    if (--depth <= 0) return pos;
                }
            }
        }
        return json.size();
    }
    while (pos < json.size() && json[pos] != ',' && json[pos] != '}' && json[pos] != ']') {
        ++pos;
    }
    return pos;
}

inline std::optional<std::string> ExtractJsonFieldString(std::string_view json, std::string_view field_name) {
    size_t pos = 0;
    while (pos < json.size()) {
        if (json[pos] == '"') {
            std::string key;
            size_t after_key = pos;
            if (!ParseJsonStringAt(json, pos, key, after_key)) break;
            size_t colon = SkipJsonWhitespace(json, after_key);
            if (colon < json.size() && json[colon] == ':') {
                size_t val_pos = SkipJsonWhitespace(json, colon + 1);
                if (key == field_name && val_pos < json.size() && json[val_pos] == '"') {
                    std::string val;
                    size_t after_val = val_pos;
                    if (ParseJsonStringAt(json, val_pos, val, after_val)) return val;
                }
                pos = after_key;
                continue;
            }
            pos = after_key;
            continue;
        }
        ++pos;
    }
    return std::nullopt;
}

inline std::vector<std::string> ExtractJsonFieldStringArray(std::string_view json, std::string_view field_name) {
    std::vector<std::string> out;
    size_t pos = 0;
    while (pos < json.size()) {
        if (json[pos] == '"') {
            std::string key;
            size_t after_key = pos;
            if (!ParseJsonStringAt(json, pos, key, after_key)) break;
            size_t colon = SkipJsonWhitespace(json, after_key);
            if (colon < json.size() && json[colon] == ':') {
                size_t val_pos = SkipJsonWhitespace(json, colon + 1);
                if (key == field_name && val_pos < json.size() && json[val_pos] == '[') {
                    size_t p = val_pos + 1;
                    while (p < json.size()) {
                        p = SkipJsonWhitespace(json, p);
                        if (p >= json.size() || json[p] == ']') break;
                        if (json[p] == '"') {
                            std::string item;
                            size_t next = p;
                            if (!ParseJsonStringAt(json, p, item, next)) break;
                            out.push_back(std::move(item));
                            p = next;
                        } else if (json[p] == ',') {
                            ++p;
                        } else {
                            p = SkipJsonValue(json, p);
                        }
                    }
                    return out;
                }
            }
            pos = after_key;
            continue;
        }
        ++pos;
    }
    return out;
}

inline std::string TargetLanguageName(std::string_view code) {
    const std::string lower = LowerAsciiCopy(TrimCopy(code));
    if (lower == "ja") return "Japanese";
    if (lower == "ko") return "Korean";
    if (lower == "fr") return "French";
    if (lower == "de") return "German";
    if (lower == "es") return "Spanish";
    if (lower == "ru") return "Russian";
    return "English";
}

inline std::string DeepLTargetLang(std::string_view code) {
    const std::string upper = UpperAsciiCopy(TrimCopy(code));
    if (upper == "EN") return "EN-US";
    if (upper == "ZH") return "ZH-HANS";
    return upper.empty() ? "EN-US" : upper;
}

inline bool IsLocalhostHost(std::string_view host) {
    const std::string h = LowerAsciiCopy(host);
    return h == "localhost" || h == "127.0.0.1" || h == "::1";
}

inline void AppendCleanTranslation(std::vector<std::string> &out, std::string_view candidate) {
    std::string clean = TrimCopy(candidate);
    if (clean.size() >= 2 &&
        ((clean.front() == '"' && clean.back() == '"') ||
         (clean.front() == '\'' && clean.back() == '\''))) {
        clean = TrimCopy(std::string_view(clean).substr(1, clean.size() - 2));
    }
    if (clean.empty()) return;
    if (std::find(out.begin(), out.end(), clean) == out.end()) {
        out.push_back(std::move(clean));
    }
}

}  // namespace detail

inline bool IsRestrictedWindowsProcess(std::string_view exe_name) {
    std::string lower = detail::LowerAsciiCopy(detail::TrimCopy(exe_name));
    size_t slash = lower.find_last_of("\\/");
    if (slash != std::string::npos) {
        lower = lower.substr(slash + 1);
    }
    static constexpr std::array<std::string_view, 14> kRestricted = {
        "windowsterminal.exe", "cmd.exe", "powershell.exe", "pwsh.exe",
        "conhost.exe", "mintty.exe", "wezterm-gui.exe", "alacritty.exe",
        "warp.exe", "hyper.exe", "1password.exe", "bitwarden.exe",
        "keepass.exe", "keepassxc.exe",
    };
    return std::find(kRestricted.begin(), kRestricted.end(), lower) != kRestricted.end();
}

inline bool ParseHttpUrl(std::string_view raw, ParsedHttpUrl &out) {
    std::string trimmed = detail::TrimCopy(raw);
    if (trimmed.empty()) return false;
    size_t scheme_sep = trimmed.find("://");
    if (scheme_sep == std::string::npos) return false;
    std::string scheme = detail::LowerAsciiCopy(trimmed.substr(0, scheme_sep));
    if (scheme != "http" && scheme != "https") return false;

    std::string_view rest = std::string_view(trimmed).substr(scheme_sep + 3);
    size_t frag_pos = rest.find('#');
    if (frag_pos != std::string_view::npos) {
        rest = rest.substr(0, frag_pos);
    }
    size_t path_pos = rest.find_first_of("/?");
    std::string_view authority = (path_pos == std::string_view::npos) ? rest : rest.substr(0, path_pos);
    std::string_view path_query = (path_pos == std::string_view::npos) ? std::string_view("/") : rest.substr(path_pos);
    if (authority.empty()) return false;

    auto parse_port = [](std::string_view port_view, uint16_t &port_out) -> bool {
        if (port_view.empty()) return false;
        for (char ch : port_view) {
            if (ch < '0' || ch > '9') return false;
        }
        char *endptr = nullptr;
        std::string port_str(port_view);
        long p = std::strtol(port_str.c_str(), &endptr, 10);
        if (endptr != port_str.c_str() + port_str.size() || p <= 0 || p > 65535) {
            return false;
        }
        port_out = static_cast<uint16_t>(p);
        return true;
    };

    std::string host;
    uint16_t port = (scheme == "https") ? 443 : 80;
    if (authority.front() == '[') {
        size_t close = authority.find(']');
        if (close == std::string_view::npos) return false;
        host = detail::LowerAsciiCopy(authority.substr(1, close - 1));
        if (close + 1 < authority.size()) {
            if (authority[close + 1] != ':') return false;
            if (!parse_port(authority.substr(close + 2), port)) return false;
        }
    } else {
        size_t colon = authority.rfind(':');
        if (colon != std::string_view::npos) {
            host = detail::LowerAsciiCopy(authority.substr(0, colon));
            if (!parse_port(authority.substr(colon + 1), port)) return false;
        } else {
            host = detail::LowerAsciiCopy(authority);
        }
    }
    if (host.empty()) return false;

    out.is_https = (scheme == "https");
    out.scheme = std::move(scheme);
    out.host = std::move(host);
    out.port = port;
    if (path_query.empty()) {
        out.path_and_query = "/";
    } else if (path_query.front() == '?') {
        out.path_and_query = "/" + std::string(path_query);
    } else {
        out.path_and_query = std::string(path_query);
    }
    return true;
}

inline std::string FormatUrlHost(std::string_view host) {
    if (host.find(':') != std::string_view::npos) {
        return "[" + std::string(host) + "]";
    }
    return std::string(host);
}

inline TranslationHttpRequest BuildTranslationRequest(TranslationProvider provider,
                                                      std::string_view endpoint_raw,
                                                      std::string_view api_key_raw,
                                                      std::string_view model_raw,
                                                      std::string_view text_raw,
                                                      std::string_view target_lang_raw) {
    TranslationHttpRequest req;
    if (provider == TranslationProvider::None) {
        req.error = "Online translation provider is disabled.";
        return req;
    }

    const std::string text = detail::TrimCopy(text_raw);
    if (text.empty()) {
        req.error = "Translation source text is empty.";
        return req;
    }

    std::string endpoint = detail::TrimCopy(endpoint_raw);
    const std::string api_key = detail::TrimCopy(api_key_raw);
    if (endpoint.empty()) {
        req.error = "Translation endpoint is empty.";
        return req;
    }

    ParsedHttpUrl parsed;
    if (!ParseHttpUrl(endpoint, parsed)) {
        req.error = "Invalid HTTP/HTTPS endpoint URL.";
        return req;
    }

    if (provider == TranslationProvider::OpenAI) {
        if (api_key.empty() && !detail::IsLocalhostHost(parsed.host)) {
            req.error = "API Key is required for remote OpenAI-compatible endpoints.";
            return req;
        }
        // Normalize base path to /chat/completions before any ?query string.
        const size_t q_pos = parsed.path_and_query.find('?');
        std::string path_part = q_pos == std::string::npos
                                    ? parsed.path_and_query
                                    : parsed.path_and_query.substr(0, q_pos);
        const std::string query_part = q_pos == std::string::npos
                                           ? std::string{}
                                           : parsed.path_and_query.substr(q_pos);
        if (path_part.find("/chat/completions") == std::string::npos) {
            if (!path_part.empty() && path_part.back() == '/') {
                path_part.pop_back();
            }
            if (path_part.empty() || path_part == "/") {
                path_part = "/v1/chat/completions";
            } else {
                path_part += "/chat/completions";
            }
        }
        parsed.path_and_query = path_part + query_part;
        const std::string model = detail::TrimCopy(model_raw).empty()
                                      ? "gpt-4o-mini"
                                      : detail::TrimCopy(model_raw);
        const std::string target_name = detail::TargetLanguageName(target_lang_raw);
        const std::string system_prompt =
            "Translate the user's Chinese text into concise, natural " + target_name +
            ". Output only the translated text (at most 3 common alternatives separated by newline if ambiguous), with no quotes or explanations.";

        req.headers.emplace_back("Content-Type", "application/json");
        if (!api_key.empty()) {
            req.headers.emplace_back("Authorization", "Bearer " + api_key);
        }
        req.body_json =
            "{\"model\":\"" + detail::EscapeJsonString(model) +
            "\",\"temperature\":0,\"messages\":[{\"role\":\"system\",\"content\":\"" +
            detail::EscapeJsonString(system_prompt) + "\"},{\"role\":\"user\",\"content\":\"" +
            detail::EscapeJsonString(text) + "\"}]}";
        req.url = parsed;
        const bool default_port = (parsed.is_https && parsed.port == 443) || (!parsed.is_https && parsed.port == 80);
        req.url_string = parsed.scheme + "://" + FormatUrlHost(parsed.host) +
                         (default_port ? "" : (":" + std::to_string(parsed.port))) +
                         parsed.path_and_query;
        req.valid = true;
        return req;
    }

    // DeepL / DeepLX
    const bool is_official_deepl =
        parsed.is_https && parsed.port == 443 &&
        (parsed.host == "api.deepl.com" || parsed.host == "api-free.deepl.com");
    if (is_official_deepl) {
        if (api_key.empty()) {
            req.error = "API Key is required for official DeepL endpoints.";
            return req;
        }
        const bool is_free = api_key.size() >= 3 &&
                             api_key.compare(api_key.size() - 3, 3, ":fx") == 0;
        parsed.host = is_free ? "api-free.deepl.com" : "api.deepl.com";
        parsed.path_and_query = "/v2/translate";
        req.headers.emplace_back("Content-Type", "application/json");
        req.headers.emplace_back("Authorization", "DeepL-Auth-Key " + api_key);
        req.body_json =
            "{\"text\":[\"" + detail::EscapeJsonString(text) +
            "\"],\"source_lang\":\"ZH\",\"target_lang\":\"" +
            detail::EscapeJsonString(detail::DeepLTargetLang(target_lang_raw)) + "\"}";
        req.url = parsed;
        req.url_string = "https://" + parsed.host + parsed.path_and_query;
        req.valid = true;
        return req;
    }

    // DeepLX compatible custom endpoint
    req.headers.emplace_back("Content-Type", "application/json");
    if (!api_key.empty()) {
        req.headers.emplace_back("Authorization", "Bearer " + api_key);
    }
    const std::string target_upper = detail::UpperAsciiCopy(detail::TrimCopy(target_lang_raw));
    req.body_json =
        "{\"text\":\"" + detail::EscapeJsonString(text) +
        "\",\"source_lang\":\"ZH\",\"target_lang\":\"" +
        detail::EscapeJsonString(target_upper.empty() ? "EN" : target_upper) + "\"}";
    req.url = parsed;
    const bool default_port = (parsed.is_https && parsed.port == 443) || (!parsed.is_https && parsed.port == 80);
    req.url_string = parsed.scheme + "://" + FormatUrlHost(parsed.host) +
                     (default_port ? "" : (":" + std::to_string(parsed.port))) +
                     parsed.path_and_query;
    req.valid = true;
    return req;
}

inline std::vector<std::string> ParseTranslationResponse(TranslationProvider provider,
                                                         std::string_view endpoint_raw,
                                                         std::string_view json_body) {
    std::vector<std::string> out;
    if (provider == TranslationProvider::None || json_body.empty()) return out;

    if (provider == TranslationProvider::OpenAI) {
        if (auto content = detail::ExtractJsonFieldString(json_body, "content")) {
            size_t pos = 0;
            while (pos < content->size()) {
                size_t end = content->find('\n', pos);
                if (end == std::string::npos) end = content->size();
                std::string_view line(*content);
                line = line.substr(pos, end - pos);
                pos = end + 1;
                std::string trimmed = detail::TrimCopy(line);
                // Strip optional leading list numbering like "1. " or "- ".
                if (trimmed.size() > 2 && std::isdigit(static_cast<unsigned char>(trimmed[0])) &&
                    (trimmed[1] == '.' || trimmed[1] == ')')) {
                    trimmed = detail::TrimCopy(std::string_view(trimmed).substr(2));
                } else if (trimmed.size() > 2 && trimmed[0] == '-' && trimmed[1] == ' ') {
                    trimmed = detail::TrimCopy(std::string_view(trimmed).substr(2));
                }
                detail::AppendCleanTranslation(out, trimmed);
                if (out.size() >= 5) break;
            }
        }
        return out;
    }

    ParsedHttpUrl parsed;
    const bool is_official_deepl =
        ParseHttpUrl(endpoint_raw, parsed) &&
        parsed.is_https && parsed.port == 443 &&
        (parsed.host == "api.deepl.com" || parsed.host == "api-free.deepl.com");
    if (is_official_deepl) {
        if (auto text = detail::ExtractJsonFieldString(json_body, "text")) {
            detail::AppendCleanTranslation(out, *text);
        }
        return out;
    }

    // DeepLX: data + alternatives
    if (auto data = detail::ExtractJsonFieldString(json_body, "data")) {
        detail::AppendCleanTranslation(out, *data);
    }
    for (const auto &alt : detail::ExtractJsonFieldStringArray(json_body, "alternatives")) {
        detail::AppendCleanTranslation(out, alt);
        if (out.size() >= 5) break;
    }
    return out;
}

}  // namespace windwhisper

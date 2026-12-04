#pragma once

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <ctime>
#include <iomanip>
#include <random>
#include <sstream>
#include <string>
#include <unordered_set>
#include <vector>

namespace windwhisper {

struct DynamicCandidate {
    std::string text;
    std::string comment;
};

namespace detail {

inline std::string TrimAscii(const std::string &s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t')) ++start;
    size_t end = s.size();
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t')) --end;
    return s.substr(start, end - start);
}

inline std::string LowerAscii(std::string s) {
    for (char &ch : s) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch - 'A' + 'a');
    }
    return s;
}

inline void ReplaceCommaWithDot(std::string &s) {
    std::replace(s.begin(), s.end(), ',', '.');
}

inline void TrimTrailingZeros(std::string &s) {
    const size_t dot = s.find('.');
    if (dot == std::string::npos) return;
    while (!s.empty() && s.back() == '0') s.pop_back();
    if (!s.empty() && s.back() == '.') s.pop_back();
}

inline std::string FormatPlainNumber(double value) {
    if (!std::isfinite(value)) return {};
    if (std::fabs(value) < 1e-12) value = 0.0;
    char buf[96]{};
    const double abs_val = std::fabs(value);
    if (abs_val >= 1e15 || (abs_val > 0.0 && abs_val < 1e-9)) {
        std::snprintf(buf, sizeof(buf), "%.10g", value);
        std::string out(buf);
        ReplaceCommaWithDot(out);
        return out;
    }
    std::snprintf(buf, sizeof(buf), "%.10f", value);
    std::string out(buf);
    ReplaceCommaWithDot(out);
    TrimTrailingZeros(out);
    if (out == "-0") out = "0";
    return out;
}

inline std::string FormatGroupedNumber(const std::string &plain) {
    if (plain.empty() || plain.find('e') != std::string::npos ||
        plain.find('E') != std::string::npos) {
        return {};
    }
    size_t start = 0;
    std::string prefix;
    if (plain[0] == '-') {
        prefix = "-";
        start = 1;
    }
    const size_t dot = plain.find('.', start);
    const std::string int_part = plain.substr(start, dot == std::string::npos ? std::string::npos : dot - start);
    if (int_part.size() < 4) return {};
    std::string grouped;
    grouped.reserve(int_part.size() + int_part.size() / 3);
    for (size_t i = 0; i < int_part.size(); ++i) {
        if (i > 0 && (int_part.size() - i) % 3 == 0) grouped.push_back(',');
        grouped.push_back(int_part[i]);
    }
    if (dot != std::string::npos) grouped += plain.substr(dot);
    return prefix + grouped;
}

class MathParser {
public:
    explicit MathParser(const std::string &expr) : expr_(expr) {}

    bool Evaluate(double *out) {
        pos_ = 0;
        depth_ = 0;
        if (!ParseExpression(out)) return false;
        SkipSpaces();
        if (pos_ != expr_.size()) return false;
        return std::isfinite(*out);
    }

private:
    static constexpr int kMaxDepth = 64;

    void SkipSpaces() {
        while (pos_ < expr_.size() &&
               (expr_[pos_] == ' ' || expr_[pos_] == '\t')) {
            ++pos_;
        }
    }

    bool MatchChar(char ch) {
        SkipSpaces();
        if (pos_ < expr_.size() && expr_[pos_] == ch) {
            ++pos_;
            return true;
        }
        return false;
    }

    bool StartsModuloOperand() {
        SkipSpaces();
        if (pos_ >= expr_.size()) return false;
        const unsigned char c = static_cast<unsigned char>(expr_[pos_]);
        return (c >= '0' && c <= '9') || c == '.' || c == '(' ||
               (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    }

    bool StartsImplicitMultiply() {
        SkipSpaces();
        if (pos_ >= expr_.size()) return false;
        const unsigned char c = static_cast<unsigned char>(expr_[pos_]);
        return c == '(' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    }

    bool ParseExpression(double *out) {
        if (++depth_ > kMaxDepth) return false;
        double lhs = 0.0;
        if (!ParseTerm(&lhs)) return false;
        while (true) {
            if (MatchChar('+')) {
                double rhs = 0.0;
                if (!ParseTerm(&rhs)) return false;
                lhs += rhs;
            } else if (MatchChar('-')) {
                double rhs = 0.0;
                if (!ParseTerm(&rhs)) return false;
                lhs -= rhs;
            } else {
                break;
            }
        }
        --depth_;
        *out = lhs;
        return std::isfinite(*out);
    }

    bool ParseTerm(double *out) {
        double lhs = 0.0;
        if (!ParseUnary(&lhs)) return false;
        while (true) {
            if (MatchChar('*')) {
                double rhs = 0.0;
                if (!ParseUnary(&rhs)) return false;
                lhs *= rhs;
            } else if (MatchChar('/')) {
                double rhs = 0.0;
                if (!ParseUnary(&rhs)) return false;
                if (rhs == 0.0) return false;
                lhs /= rhs;
            } else if (MatchChar('%')) {
                if (StartsModuloOperand()) {
                    double rhs = 0.0;
                    if (!ParseUnary(&rhs)) return false;
                    if (rhs == 0.0) return false;
                    lhs = std::fmod(lhs, rhs);
                } else {
                    lhs /= 100.0;
                }
            } else if (StartsImplicitMultiply()) {
                double rhs = 0.0;
                if (!ParseUnary(&rhs)) return false;
                lhs *= rhs;
            } else {
                break;
            }
        }
        *out = lhs;
        return std::isfinite(*out);
    }

    bool ParseUnary(double *out) {
        if (MatchChar('+')) return ParseUnary(out);
        if (MatchChar('-')) {
            double val = 0.0;
            if (!ParseUnary(&val)) return false;
            *out = -val;
            return true;
        }
        return ParsePower(out);
    }

    bool ParsePower(double *out) {
        double base = 0.0;
        if (!ParsePostfix(&base)) return false;
        if (MatchChar('^')) {
            double exp_val = 0.0;
            if (!ParseUnary(&exp_val)) return false;
            base = std::pow(base, exp_val);
            if (!std::isfinite(base)) return false;
        }
        *out = base;
        return true;
    }

    bool ParsePostfix(double *out) {
        if (!ParsePrimary(out)) return false;
        while (true) {
            SkipSpaces();
            if (pos_ < expr_.size() && expr_[pos_] == '%') {
                // Peek past '%' to see if it's binary modulo; if so, let ParseTerm consume it.
                const size_t saved = pos_;
                ++pos_;
                const bool binary_mod = StartsModuloOperand();
                pos_ = saved;
                if (binary_mod) break;
                ++pos_;
                *out /= 100.0;
            } else {
                break;
            }
        }
        return true;
    }

    bool ParsePrimary(double *out) {
        SkipSpaces();
        if (pos_ >= expr_.size()) return false;
        if (expr_[pos_] == '(') {
            ++pos_;
            if (!ParseExpression(out)) return false;
            return MatchChar(')');
        }
        const unsigned char c = static_cast<unsigned char>(expr_[pos_]);
        if ((c >= '0' && c <= '9') || c == '.') {
            return ParseNumber(out);
        }
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
            return ParseIdentifier(out);
        }
        return false;
    }

    bool ParseNumber(double *out) {
        SkipSpaces();
        const size_t start = pos_;
        if (pos_ + 2 <= expr_.size() && expr_[pos_] == '0' &&
            (expr_[pos_ + 1] == 'x' || expr_[pos_ + 1] == 'X')) {
            pos_ += 2;
            uint64_t val = 0;
            size_t digits = 0;
            while (pos_ < expr_.size()) {
                const char ch = expr_[pos_];
                int d = -1;
                if (ch >= '0' && ch <= '9') d = ch - '0';
                else if (ch >= 'a' && ch <= 'f') d = 10 + (ch - 'a');
                else if (ch >= 'A' && ch <= 'F') d = 10 + (ch - 'A');
                else break;
                val = (val << 4) + static_cast<uint64_t>(d);
                ++pos_;
                ++digits;
            }
            if (digits == 0) return false;
            *out = static_cast<double>(val);
            return true;
        }
        if (pos_ + 2 <= expr_.size() && expr_[pos_] == '0' &&
            (expr_[pos_ + 1] == 'b' || expr_[pos_ + 1] == 'B')) {
            pos_ += 2;
            uint64_t val = 0;
            size_t digits = 0;
            while (pos_ < expr_.size() && (expr_[pos_] == '0' || expr_[pos_] == '1')) {
                val = (val << 1) + static_cast<uint64_t>(expr_[pos_] - '0');
                ++pos_;
                ++digits;
            }
            if (digits == 0) return false;
            *out = static_cast<double>(val);
            return true;
        }

        bool saw_digit = false;
        while (pos_ < expr_.size() && expr_[pos_] >= '0' && expr_[pos_] <= '9') {
            saw_digit = true;
            ++pos_;
        }
        if (pos_ < expr_.size() && expr_[pos_] == '.') {
            ++pos_;
            while (pos_ < expr_.size() && expr_[pos_] >= '0' && expr_[pos_] <= '9') {
                saw_digit = true;
                ++pos_;
            }
        }
        if (!saw_digit) return false;
        if (pos_ < expr_.size() && (expr_[pos_] == 'e' || expr_[pos_] == 'E')) {
            const size_t exp_pos = pos_;
            ++pos_;
            if (pos_ < expr_.size() && (expr_[pos_] == '+' || expr_[pos_] == '-')) {
                ++pos_;
            }
            size_t exp_digits = 0;
            while (pos_ < expr_.size() && expr_[pos_] >= '0' && expr_[pos_] <= '9') {
                ++pos_;
                ++exp_digits;
            }
            if (exp_digits == 0) pos_ = exp_pos;
        }
        const std::string token = expr_.substr(start, pos_ - start);
        try {
            size_t used = 0;
            const double val = std::stod(token, &used);
            if (used != token.size() || !std::isfinite(val)) return false;
            *out = val;
            return true;
        } catch (...) {
            return false;
        }
    }

    bool ParseIdentifier(double *out) {
        SkipSpaces();
        const size_t start = pos_;
        while (pos_ < expr_.size()) {
            const unsigned char c = static_cast<unsigned char>(expr_[pos_]);
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9')) {
                ++pos_;
            } else {
                break;
            }
        }
        const std::string name = LowerAscii(expr_.substr(start, pos_ - start));
        if (name == "pi") {
            *out = 3.14159265358979323846;
            return true;
        }
        if (name == "e") {
            *out = 2.71828182845904523536;
            return true;
        }
        if (!MatchChar('(')) return false;
        std::vector<double> args;
        if (!MatchChar(')')) {
            while (true) {
                double arg = 0.0;
                if (!ParseExpression(&arg)) return false;
                args.push_back(arg);
                if (MatchChar(',')) continue;
                if (MatchChar(')')) break;
                return false;
            }
        }
        if (args.size() == 1) {
            const double x = args[0];
            if (name == "sqrt") { if (x < 0) return false; *out = std::sqrt(x); }
            else if (name == "abs") { *out = std::fabs(x); }
            else if (name == "sin") { *out = std::sin(x); }
            else if (name == "cos") { *out = std::cos(x); }
            else if (name == "tan") { *out = std::tan(x); }
            else if (name == "ln") { if (x <= 0) return false; *out = std::log(x); }
            else if (name == "log") { if (x <= 0) return false; *out = std::log10(x); }
            else if (name == "log2") { if (x <= 0) return false; *out = std::log2(x); }
            else if (name == "exp") { *out = std::exp(x); }
            else if (name == "floor") { *out = std::floor(x); }
            else if (name == "ceil") { *out = std::ceil(x); }
            else if (name == "round") { *out = std::round(x); }
            else return false;
            return std::isfinite(*out);
        }
        if (args.size() == 2) {
            if (name == "pow") { *out = std::pow(args[0], args[1]); }
            else if (name == "max") { *out = (std::max)(args[0], args[1]); }
            else if (name == "min") { *out = (std::min)(args[0], args[1]); }
            else return false;
            return std::isfinite(*out);
        }
        return false;
    }

    const std::string &expr_;
    size_t pos_ = 0;
    int depth_ = 0;
};

inline std::tm LocalTimeFromUnix(std::time_t t) {
    std::tm out{};
#ifdef _WIN32
    localtime_s(&out, &t);
#else
    localtime_r(&t, &out);
#endif
    return out;
}

inline std::tm UtcTimeFromUnix(std::time_t t) {
    std::tm out{};
#ifdef _WIN32
    gmtime_s(&out, &t);
#else
    gmtime_r(&t, &out);
#endif
    return out;
}

inline std::string FormatTimeZoneOffset(std::time_t t) {
    std::tm local_tm = LocalTimeFromUnix(t);
    std::tm utc_tm = UtcTimeFromUnix(t);
    local_tm.tm_isdst = 0;
    utc_tm.tm_isdst = 0;
    const auto local_sec = static_cast<int64_t>(std::mktime(&local_tm));
    const auto utc_sec = static_cast<int64_t>(std::mktime(&utc_tm));
    const int64_t diff_min = (local_sec - utc_sec) / 60;
    const char sign = diff_min >= 0 ? '+' : '-';
    const int64_t abs_min = diff_min >= 0 ? diff_min : -diff_min;
    char buf[16]{};
    std::snprintf(buf, sizeof(buf), "%c%02d:%02d", sign,
                  static_cast<int>(abs_min / 60),
                  static_cast<int>(abs_min % 60));
    return buf;
}

inline bool IsLeapYear(int y) {
    return (y % 4 == 0 && y % 100 != 0) || (y % 400 == 0);
}

inline int IsoWeeksInYear(int y) {
    const int yy = y - 1;
    const int jan1 = (1 + yy + yy / 4 - yy / 100 + yy / 400) % 7;
    return (jan1 == 4 || (IsLeapYear(y) && jan1 == 3)) ? 53 : 52;
}

inline std::string FormatIsoWeek(const std::tm &tm) {
    int year = tm.tm_year + 1900;
    const int yday = tm.tm_yday + 1;
    const int dow = tm.tm_wday == 0 ? 7 : tm.tm_wday;
    int week = (yday - dow + 10) / 7;
    if (week < 1) {
        --year;
        week = IsoWeeksInYear(year);
    } else if (week > IsoWeeksInYear(year)) {
        ++year;
        week = 1;
    }
    char buf[16]{};
    std::snprintf(buf, sizeof(buf), "%04d-W%02d", year, week);
    return buf;
}

inline std::mt19937_64 &SharedRng() {
    thread_local std::mt19937_64 rng([] {
        std::random_device rd;
        uint64_t seed = (static_cast<uint64_t>(rd()) << 32) ^ static_cast<uint64_t>(rd());
        seed ^= static_cast<uint64_t>(
            std::chrono::high_resolution_clock::now().time_since_epoch().count());
        return seed;
    }());
    return rng;
}

inline std::string GenerateUuidV4(bool uppercase, bool compact) {
    std::array<uint8_t, 16> bytes{};
    auto &rng = SharedRng();
    for (size_t i = 0; i < 16; i += 8) {
        const uint64_t r = rng();
        for (size_t j = 0; j < 8; ++j) {
            bytes[i + j] = static_cast<uint8_t>((r >> (j * 8)) & 0xFF);
        }
    }
    bytes[6] = static_cast<uint8_t>((bytes[6] & 0x0F) | 0x40);
    bytes[8] = static_cast<uint8_t>((bytes[8] & 0x3F) | 0x80);
    const char *hex = uppercase ? "0123456789ABCDEF" : "0123456789abcdef";
    std::string out;
    out.reserve(compact ? 32 : 36);
    for (size_t i = 0; i < 16; ++i) {
        if (!compact && (i == 4 || i == 6 || i == 8 || i == 10)) out.push_back('-');
        out.push_back(hex[(bytes[i] >> 4) & 0x0F]);
        out.push_back(hex[bytes[i] & 0x0F]);
    }
    return out;
}

inline std::string RandomFromAlphabet(const char *alphabet, size_t alphabet_len, size_t count) {
    auto &rng = SharedRng();
    std::uniform_int_distribution<size_t> dist(0, alphabet_len - 1);
    std::string out;
    out.reserve(count);
    for (size_t i = 0; i < count; ++i) out.push_back(alphabet[dist(rng)]);
    return out;
}

}  // namespace detail

inline std::string FormatChineseCurrency(double value) {
    if (!std::isfinite(value) || value < 0.0 || value >= 1e12) return {};
    const long long total_cents = std::llround(value * 100.0);
    if (total_cents < 0) return {};
    if (total_cents == 0) return "零元整";

    static constexpr const char *kDigits[] = {
        "零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"
    };
    static constexpr const char *kUnits[] = {"", "拾", "佰", "仟"};
    static constexpr const char *kSections[] = {"", "万", "亿"};

    const long long yuan = total_cents / 100;
    const int jiao = static_cast<int>((total_cents / 10) % 10);
    const int fen = static_cast<int>(total_cents % 10);

    std::string out;
    if (yuan > 0) {
        std::vector<int> sections;
        long long rem = yuan;
        while (rem > 0) {
            sections.push_back(static_cast<int>(rem % 10000));
            rem /= 10000;
        }
        bool need_zero = false;
        for (size_t idx = sections.size(); idx-- > 0;) {
            const int sec = sections[idx];
            if (sec == 0) {
                need_zero = true;
                continue;
            }
            if (need_zero || (!out.empty() && sec < 1000)) {
                out += "零";
            }
            need_zero = false;
            int digits[4] = {
                sec % 10, (sec / 10) % 10, (sec / 100) % 10, (sec / 1000) % 10
            };
            bool sec_zero = false;
            for (int pos = 3; pos >= 0; --pos) {
                if (digits[pos] == 0) {
                    if (pos < 3 && sec >= (1 << pos)) {
                        // Track inner zero only after at least one non-zero digit in this section.
                        bool has_higher = false;
                        for (int h = 3; h > pos; --h) {
                            if (digits[h] != 0) has_higher = true;
                        }
                        if (has_higher) sec_zero = true;
                    }
                } else {
                    if (sec_zero) {
                        out += "零";
                        sec_zero = false;
                    }
                    out += kDigits[digits[pos]];
                    out += kUnits[pos];
                }
            }
            out += kSections[idx];
            if (sec % 10 == 0) need_zero = true;
        }
        out += "元";
    }

    if (jiao == 0 && fen == 0) {
        out += "整";
    } else {
        if (jiao == 0) {
            if (yuan > 0) out += "零";
        } else {
            out += kDigits[jiao];
            out += "角";
        }
        if (fen > 0) {
            out += kDigits[fen];
            out += "分";
        }
    }
    return out;
}

inline std::vector<DynamicCandidate> EvaluateCalculatorExpression(const std::string &raw_expr) {
    const std::string expr = detail::TrimAscii(raw_expr);
    if (expr.empty()) return {};

    detail::MathParser parser(expr);
    double value = 0.0;
    if (!parser.Evaluate(&value)) return {};

    const std::string plain = detail::FormatPlainNumber(value);
    if (plain.empty()) return {};

    std::vector<DynamicCandidate> result;
    std::unordered_set<std::string> seen;
    auto push = [&](const std::string &text, const std::string &comment) {
        if (!text.empty() && seen.insert(text).second) {
            result.push_back({text, comment});
        }
    };

    push(plain, "= " + expr);
    push(expr + "=" + plain, "算式");

    if (std::fabs(value) >= 1000.0) {
        push(detail::FormatGroupedNumber(plain), "千分位");
    }
    if (value >= 0.0 && value < 1e12) {
        push(FormatChineseCurrency(value), "人民币大写");
    }
    if (value >= 0.0 && value <= 281474976710655.0 && std::floor(value) == value) {
        char hex_buf[32]{};
        std::snprintf(hex_buf, sizeof(hex_buf), "0x%llX",
                      static_cast<unsigned long long>(value));
        push(hex_buf, "十六进制");
    }
    return result;
}

inline bool HasPrefixCommandMatch(const std::string &raw_cmd) {
    const std::string cmd = detail::LowerAscii(raw_cmd);
    if (cmd.empty()) return true;
    static constexpr const char *kCommands[] = {
        "date", "rq", "time", "sj", "now", "dt", "ts", "week", "xq", "iso",
        "uuid", "rand", "pwd", "arrow", "jt", "math", "fh", "check", "dg",
        "num", "help"
    };
    for (const char *name : kCommands) {
        if (std::string(name).rfind(cmd, 0) == 0) return true;
    }
    return false;
}

inline std::vector<DynamicCandidate> EvaluatePrefixCommand(
    const std::string &raw_cmd, bool ascii_punct, bool full_shape,
    int64_t now_ms = 0) {
    if (now_ms <= 0) {
        now_ms = static_cast<int64_t>(
            std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch()).count());
    }
    const std::time_t now_sec = static_cast<std::time_t>(now_ms / 1000);
    const std::tm local_tm = detail::LocalTimeFromUnix(now_sec);
    const std::tm utc_tm = detail::UtcTimeFromUnix(now_sec);
    const std::string tz_offset = detail::FormatTimeZoneOffset(now_sec);

    auto fmt_date = [&](const char *sep) {
        char buf[32]{};
        std::snprintf(buf, sizeof(buf), "%04d%s%02d%s%02d",
                      local_tm.tm_year + 1900, sep, local_tm.tm_mon + 1, sep,
                      local_tm.tm_mday);
        return std::string(buf);
    };
    auto fmt_date_zh = [&] {
        char buf[32]{};
        std::snprintf(buf, sizeof(buf), "%04d年%02d月%02d日",
                      local_tm.tm_year + 1900, local_tm.tm_mon + 1,
                      local_tm.tm_mday);
        return std::string(buf);
    };
    auto fmt_time = [&](bool with_sec) {
        char buf[32]{};
        if (with_sec) {
            std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d",
                          local_tm.tm_hour, local_tm.tm_min, local_tm.tm_sec);
        } else {
            std::snprintf(buf, sizeof(buf), "%02d:%02d",
                          local_tm.tm_hour, local_tm.tm_min);
        }
        return std::string(buf);
    };
    auto fmt_time_zh = [&] {
        char buf[32]{};
        std::snprintf(buf, sizeof(buf), "%02d时%02d分%02d秒",
                      local_tm.tm_hour, local_tm.tm_min, local_tm.tm_sec);
        return std::string(buf);
    };
    auto fmt_iso_local = [&] {
        char buf[48]{};
        std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d%s",
                      local_tm.tm_year + 1900, local_tm.tm_mon + 1, local_tm.tm_mday,
                      local_tm.tm_hour, local_tm.tm_min, local_tm.tm_sec,
                      tz_offset.c_str());
        return std::string(buf);
    };
    auto fmt_iso_utc = [&] {
        char buf[48]{};
        std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02dZ",
                      utc_tm.tm_year + 1900, utc_tm.tm_mon + 1, utc_tm.tm_mday,
                      utc_tm.tm_hour, utc_tm.tm_min, utc_tm.tm_sec);
        return std::string(buf);
    };
    auto fmt_file_ts = [&] {
        char buf[32]{};
        std::snprintf(buf, sizeof(buf), "%04d%02d%02d_%02d%02d%02d",
                      local_tm.tm_year + 1900, local_tm.tm_mon + 1, local_tm.tm_mday,
                      local_tm.tm_hour, local_tm.tm_min, local_tm.tm_sec);
        return std::string(buf);
    };

    static constexpr const char *kWeekdaysZh[] = {
        "星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"
    };
    static constexpr const char *kWeekdaysShort[] = {
        "周日", "周一", "周二", "周三", "周四", "周五", "周六"
    };
    static constexpr const char *kWeekdaysEn[] = {
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"
    };
    const int wday = (local_tm.tm_wday >= 0 && local_tm.tm_wday <= 6) ? local_tm.tm_wday : 0;

    auto for_command = [&](const std::string &name) -> std::vector<DynamicCandidate> {
        if (name == "date" || name == "rq") {
            return {
                {fmt_date("-"), "ISO 日期"},
                {fmt_date("/"), "斜杠日期"},
                {fmt_date_zh(), "中文日期"},
                {fmt_date(""), "紧凑日期"}
            };
        }
        if (name == "time" || name == "sj") {
            return {
                {fmt_time(true), "24小时制"},
                {fmt_time(false), "时:分"},
                {fmt_time_zh(), "中文时间"}
            };
        }
        if (name == "now" || name == "dt") {
            return {
                {fmt_date("-") + " " + fmt_time(true), "日期时间"},
                {fmt_iso_local(), "ISO 8601"},
                {fmt_iso_utc(), "UTC ISO"},
                {fmt_file_ts(), "文件名时间戳"}
            };
        }
        if (name == "ts") {
            return {
                {std::to_string(static_cast<long long>(now_sec)), "秒级 Unix"},
                {std::to_string(static_cast<long long>(now_ms)), "毫秒级 Unix"}
            };
        }
        if (name == "week" || name == "xq") {
            return {
                {kWeekdaysZh[wday], "星期"},
                {kWeekdaysShort[wday], "简称"},
                {kWeekdaysEn[wday], "English"},
                {detail::FormatIsoWeek(local_tm), "ISO 周数"}
            };
        }
        if (name == "iso") {
            return {
                {fmt_iso_local(), "本地 ISO 8601"},
                {fmt_iso_utc(), "UTC ISO 8601"}
            };
        }
        if (name == "uuid") {
            return {
                {detail::GenerateUuidV4(false, false), "UUID v4 小写"},
                {detail::GenerateUuidV4(true, false), "UUID v4 大写"},
                {detail::GenerateUuidV4(false, true), "无连字符"}
            };
        }
        if (name == "rand") {
            static constexpr char kDigits[] = "0123456789";
            static constexpr char kHex[] = "0123456789abcdef";
            static constexpr char kAlnum[] =
                "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
            std::uniform_int_distribution<int> dist99(0, 99);
            return {
                {detail::RandomFromAlphabet(kDigits, 10, 6), "6位随机数字"},
                {std::to_string(dist99(detail::SharedRng())), "0-99 随机数"},
                {detail::RandomFromAlphabet(kHex, 16, 8), "8位 Hex"},
                {detail::RandomFromAlphabet(kAlnum, 62, 16), "16位随机串"}
            };
        }
        if (name == "pwd") {
            static constexpr char kStrong[] =
                "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!@#$%^&*-_+=";
            static constexpr char kAlnum[] =
                "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
            return {
                {detail::RandomFromAlphabet(kStrong, sizeof(kStrong) - 1, 16), "16位强密码"},
                {detail::RandomFromAlphabet(kStrong, sizeof(kStrong) - 1, 24), "24位强密码"},
                {detail::RandomFromAlphabet(kAlnum, sizeof(kAlnum) - 1, 12), "12位字母数字"}
            };
        }
        if (name == "arrow" || name == "jt") {
            return {
                {"→", "右箭头"}, {"←", "左箭头"}, {"↑", "上箭头"}, {"↓", "下箭头"},
                {"↔", "双向"}, {"⇒", "推导"}, {"⇐", "反向推导"}, {"⇔", "等价"}
            };
        }
        if (name == "math" || name == "fh") {
            return {
                {"×", "乘"}, {"÷", "除"}, {"±", "正负"}, {"≠", "不等"},
                {"≤", "小于等于"}, {"≥", "大于等于"}, {"≈", "约等"}, {"∞", "无穷"},
                {"√", "根号"}, {"π", "圆周率"}
            };
        }
        if (name == "check" || name == "dg") {
            return {
                {"✅", "通过"}, {"❌", "拒绝"}, {"⚠️", "警告"}, {"✓", "对勾"},
                {"✗", "叉号"}, {"★", "实星"}, {"☆", "空星"}, {"•", "圆点"}
            };
        }
        if (name == "num") {
            return {
                {"①", "1"}, {"②", "2"}, {"③", "3"}, {"④", "4"}, {"⑤", "5"},
                {"⑥", "6"}, {"⑦", "7"}, {"⑧", "8"}, {"⑨", "9"}, {"⑩", "10"}
            };
        }
        if (name == "help") {
            return {
                {"=1024*16", "实时计算器"},
                {";date", "当前日期"},
                {";time", "当前时间"},
                {";now", "日期时间"},
                {";ts", "Unix 时间戳"},
                {";week", "星期与周数"},
                {";uuid", "随机 UUID"},
                {";rand", "随机数/串"},
                {";pwd", "随机密码"},
                {";arrow", "箭头符号"},
                {";math", "数学符号"},
                {";check", "勾选/状态符号"},
                {";num", "带圈数字 ①-⑩"}
            };
        }
        return {};
    };

    const std::string cmd = detail::LowerAscii(raw_cmd);
    if (cmd.empty()) {
        const std::string semicolon = (ascii_punct && !full_shape) ? ";" : "\xEF\xBC\x9B";
        return {
            {semicolon, "分号 (输入 ;date ;ts ;uuid ;help)"},
            {fmt_date("-"), ";date 日期"},
            {std::to_string(static_cast<long long>(now_sec)), ";ts 时间戳"},
            {detail::GenerateUuidV4(false, false), ";uuid"},
            {fmt_time(true), ";time 时间"}
        };
    }

    auto exact = for_command(cmd);
    if (!exact.empty()) return exact;

    static constexpr const char *kOrderedCommands[] = {
        "date", "time", "now", "ts", "week", "iso", "uuid", "rand", "pwd",
        "arrow", "math", "check", "num", "help", "rq", "sj", "dt", "xq", "jt",
        "fh", "dg"
    };
    std::vector<DynamicCandidate> out;
    std::unordered_set<std::string> seen;
    for (const char *name : kOrderedCommands) {
        if (std::string(name).rfind(cmd, 0) != 0) continue;
        auto items = for_command(name);
        if (items.empty()) continue;
        auto first = items.front();
        if (seen.insert(first.text).second) {
            first.comment = std::string(";") + name + " " + first.comment;
            out.push_back(std::move(first));
        }
    }
    return out;
}

}  // namespace windwhisper

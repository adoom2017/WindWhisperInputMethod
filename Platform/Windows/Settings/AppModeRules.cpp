#include "AppModeRules.h"

#ifdef _WIN32
#include <windows.h>
#endif

#include <algorithm>
#include <cctype>
#include <fstream>
#include <sstream>

namespace fengyu {
namespace {

constexpr char kDefaultHeader[] = "# 进程名<Tab>ascii|chinese";

std::string TrimAscii(std::string_view value) {
    size_t begin = 0;
    size_t end = value.size();
    while (begin < end &&
           (value[begin] == ' ' || value[begin] == '\t' ||
            value[begin] == '\r' || value[begin] == '\n')) {
        ++begin;
    }
    while (end > begin &&
           (value[end - 1] == ' ' || value[end - 1] == '\t' ||
            value[end - 1] == '\r' || value[end - 1] == '\n')) {
        --end;
    }
    return std::string(value.substr(begin, end - begin));
}

std::string LowercaseAscii(std::string value) {
    std::transform(value.begin(), value.end(), value.begin(),
                   [](unsigned char ch) {
                       return static_cast<char>(std::tolower(ch));
                   });
    return value;
}

void SetError(std::string *error_message, const std::string &message) {
    if (error_message) *error_message = message;
}

}  // namespace

std::string NormalizeProcessName(std::string_view raw_path_or_name) {
    std::string trimmed = TrimAscii(raw_path_or_name);
    if (trimmed.empty()) return {};
    const size_t slash = trimmed.find_last_of("\\/");
    if (slash != std::string::npos) {
        trimmed = trimmed.substr(slash + 1);
    }
    trimmed = TrimAscii(trimmed);
    if (trimmed.empty()) return {};
    for (char ch : trimmed) {
        if (ch == '\t' || ch == '\r' || ch == '\n') return {};
    }
    return LowercaseAscii(std::move(trimmed));
}

std::optional<AppInputMode> ParseAppInputModeToken(std::string_view token) {
    const std::string normalized = LowercaseAscii(TrimAscii(token));
    if (normalized == "ascii" || normalized == "english" || normalized == "en") {
        return AppInputMode::Ascii;
    }
    if (normalized == "chinese" || normalized == "zh" || normalized == "cn") {
        return AppInputMode::Chinese;
    }
    return std::nullopt;
}

const char *AppInputModeToToken(AppInputMode mode) {
    return mode == AppInputMode::Ascii ? "ascii" : "chinese";
}

const std::vector<AppModeRule> &BuiltInAppModeRules() {
    static const std::vector<AppModeRule> kRules = {
        // English/ASCII default: editors, IDEs, and terminals.
        {"code.exe", AppInputMode::Ascii},
        {"code - insiders.exe", AppInputMode::Ascii},
        {"cursor.exe", AppInputMode::Ascii},
        {"windowsterminal.exe", AppInputMode::Ascii},
        {"powershell.exe", AppInputMode::Ascii},
        {"pwsh.exe", AppInputMode::Ascii},
        {"cmd.exe", AppInputMode::Ascii},
        {"devenv.exe", AppInputMode::Ascii},
        {"idea64.exe", AppInputMode::Ascii},
        {"clion64.exe", AppInputMode::Ascii},
        {"pycharm64.exe", AppInputMode::Ascii},
        {"wezterm-gui.exe", AppInputMode::Ascii},
        {"alacritty.exe", AppInputMode::Ascii},
        // Chinese default: IM and chat apps.
        {"wechat.exe", AppInputMode::Chinese},
        {"weixin.exe", AppInputMode::Chinese},
        {"feishu.exe", AppInputMode::Chinese},
        {"lark.exe", AppInputMode::Chinese},
        {"dingtalk.exe", AppInputMode::Chinese},
        {"qq.exe", AppInputMode::Chinese},
        {"tim.exe", AppInputMode::Chinese},
    };
    return kRules;
}

std::optional<AppInputMode> LookupBuiltInAppMode(std::string_view process_name) {
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return std::nullopt;
    for (const auto &rule : BuiltInAppModeRules()) {
        if (rule.process_name == normalized) {
            return rule.mode;
        }
    }
    return std::nullopt;
}

bool ParseAppModeRulesTsv(std::string_view content,
                          AppModeRuleDocument *document,
                          std::string *error_message) {
    if (!document) {
        SetError(error_message, "app rules document is null");
        return false;
    }
    *document = {};
    if (content.size() >= 3 &&
        static_cast<unsigned char>(content[0]) == 0xEF &&
        static_cast<unsigned char>(content[1]) == 0xBB &&
        static_cast<unsigned char>(content[2]) == 0xBF) {
        content.remove_prefix(3);
    }

    size_t pos = 0;
    size_t line_number = 0;
    while (pos <= content.size()) {
        const size_t newline = content.find('\n', pos);
        const bool is_last = (newline == std::string_view::npos);
        std::string_view raw_line =
            is_last ? content.substr(pos) : content.substr(pos, newline - pos);
        if (is_last && raw_line.empty() && pos == content.size()) {
            break;
        }
        ++line_number;
        if (!raw_line.empty() && raw_line.back() == '\r') {
            raw_line.remove_suffix(1);
        }
        const std::string trimmed = TrimAscii(raw_line);
        if (!trimmed.empty()) {
            if (trimmed[0] == '#') {
                document->comments.emplace_back(raw_line);
            } else {
                const size_t tab = raw_line.find('\t');
                if (tab == std::string_view::npos ||
                    raw_line.find('\t', tab + 1) != std::string_view::npos) {
                    SetError(error_message,
                             "Invalid TSV format at line " +
                                 std::to_string(line_number));
                    return false;
                }
                const std::string proc =
                    NormalizeProcessName(raw_line.substr(0, tab));
                const auto mode =
                    ParseAppInputModeToken(raw_line.substr(tab + 1));
                if (proc.empty() || !mode.has_value()) {
                    SetError(error_message,
                             "Invalid process name or mode at line " +
                                 std::to_string(line_number));
                    return false;
                }
                SetUserAppModeRule(document, proc, *mode, nullptr);
            }
        }
        if (is_last) break;
        pos = newline + 1;
    }
    if (error_message) error_message->clear();
    return true;
}

std::string SerializeAppModeRulesTsv(const AppModeRuleDocument &document) {
    std::ostringstream out;
    out << kDefaultHeader << '\n';
    for (const std::string &comment : document.comments) {
        if (comment != kDefaultHeader) {
            out << comment << '\n';
        }
    }
    for (const AppModeRule &rule : document.rules) {
        const std::string proc = NormalizeProcessName(rule.process_name);
        if (proc.empty()) continue;
        out << proc << '\t' << AppInputModeToToken(rule.mode) << '\n';
    }
    return out.str();
}

bool SetUserAppModeRule(AppModeRuleDocument *document,
                        std::string_view process_name,
                        AppInputMode mode,
                        std::string *error_message) {
    if (!document) {
        SetError(error_message, "app rules document is null");
        return false;
    }
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) {
        SetError(error_message, "process name cannot be empty");
        return false;
    }
    for (auto &rule : document->rules) {
        if (rule.process_name == normalized) {
            rule.mode = mode;
            if (error_message) error_message->clear();
            return true;
        }
    }
    document->rules.push_back({normalized, mode});
    if (error_message) error_message->clear();
    return true;
}

bool RemoveUserAppModeRule(AppModeRuleDocument *document,
                           std::string_view process_name) {
    if (!document) return false;
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return false;
    const auto original_size = document->rules.size();
    document->rules.erase(
        std::remove_if(document->rules.begin(), document->rules.end(),
                       [&](const AppModeRule &rule) {
                           return rule.process_name == normalized;
                       }),
        document->rules.end());
    return document->rules.size() != original_size;
}

std::optional<AppInputMode> FindUserAppModeRule(
    const AppModeRuleDocument &document, std::string_view process_name) {
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return std::nullopt;
    for (const auto &rule : document.rules) {
        if (rule.process_name == normalized) {
            return rule.mode;
        }
    }
    return std::nullopt;
}

std::optional<AppInputMode> ResolveAppInputMode(
    std::string_view process_name,
    const AppModeRuleDocument &user_rules,
    bool remember_app_mode,
    std::optional<AppInputMode> remembered_mode) {
    if (remember_app_mode && remembered_mode.has_value()) {
        return remembered_mode;
    }
    if (const auto user = FindUserAppModeRule(user_rules, process_name)) {
        return user;
    }
    return LookupBuiltInAppMode(process_name);
}

bool LoadAppModeRulesFile(const std::filesystem::path &path,
                          AppModeRuleDocument *document,
                          std::string *error_message) {
    if (!document || path.empty()) {
        SetError(error_message, "invalid app rules file path");
        return false;
    }
    *document = {};
    std::error_code fs_error;
    if (!std::filesystem::exists(path, fs_error) || fs_error) {
        if (error_message) error_message->clear();
        return true;
    }
    std::ifstream input(path, std::ios::binary);
    if (!input) {
        SetError(error_message, "failed to open app_rules.tsv");
        return false;
    }
    std::string content((std::istreambuf_iterator<char>(input)),
                        std::istreambuf_iterator<char>());
    if (input.bad()) {
        SetError(error_message, "failed to read app_rules.tsv");
        return false;
    }
    return ParseAppModeRulesTsv(content, document, error_message);
}

bool SaveAppModeRulesFile(const std::filesystem::path &path,
                          const AppModeRuleDocument &document,
                          std::string *error_message) {
    if (path.empty()) {
        SetError(error_message, "invalid app rules file path");
        return false;
    }
    std::error_code fs_error;
    if (path.has_parent_path()) {
        std::filesystem::create_directories(path.parent_path(), fs_error);
        if (fs_error) {
            SetError(error_message, "failed to create app rules directory");
            return false;
        }
    }
    std::filesystem::path temporary = path;
    temporary += ".tmp";
    const std::string serialized = SerializeAppModeRulesTsv(document);
    std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
    if (!output) {
        SetError(error_message, "failed to open temporary app rules file");
        return false;
    }
    output.write(serialized.data(),
                 static_cast<std::streamsize>(serialized.size()));
    output.close();
    if (!output) {
        std::filesystem::remove(temporary, fs_error);
        SetError(error_message, "failed to write app rules file");
        return false;
    }
#ifdef _WIN32
    if (!MoveFileExW(temporary.c_str(), path.c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        std::filesystem::remove(temporary, fs_error);
        SetError(error_message, "failed to atomically replace app_rules.tsv");
        return false;
    }
#else
    std::filesystem::rename(temporary, path, fs_error);
    if (fs_error) {
        std::filesystem::remove(temporary, fs_error);
        SetError(error_message, "failed to replace app_rules.tsv");
        return false;
    }
#endif
    if (error_message) error_message->clear();
    return true;
}

}  // namespace fengyu

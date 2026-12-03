#pragma once

#include <filesystem>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace fengyu {

enum class AppInputMode {
    Chinese = 0,
    Ascii = 1,
};

struct AppModeRule {
    std::string process_name;  // normalized lowercase executable basename, e.g. "code.exe"
    AppInputMode mode = AppInputMode::Chinese;
};

struct AppModeRuleDocument {
    std::vector<std::string> comments;
    std::vector<AppModeRule> rules;
};

// Extract the executable basename (after the last '\' or '/') and lowercase
// ASCII characters. Leading/trailing whitespace is trimmed.
std::string NormalizeProcessName(std::string_view raw_path_or_name);

// Parse "ascii" / "chinese" (case-insensitive, trimmed).
std::optional<AppInputMode> ParseAppInputModeToken(std::string_view token);
const char *AppInputModeToToken(AppInputMode mode);

// Built-in default rules (case-insensitive executable basename).
const std::vector<AppModeRule> &BuiltInAppModeRules();
std::optional<AppInputMode> LookupBuiltInAppMode(std::string_view process_name);

// Parse and serialize app_rules.tsv (UTF-8, optional BOM, LF/CRLF).
// Format: process.exe<Tab>ascii|chinese
bool ParseAppModeRulesTsv(std::string_view content,
                          AppModeRuleDocument *document,
                          std::string *error_message = nullptr);
std::string SerializeAppModeRulesTsv(const AppModeRuleDocument &document);

// In-memory mutations and lookups for user rules.
bool SetUserAppModeRule(AppModeRuleDocument *document,
                        std::string_view process_name,
                        AppInputMode mode,
                        std::string *error_message = nullptr);
bool RemoveUserAppModeRule(AppModeRuleDocument *document,
                           std::string_view process_name);
std::optional<AppInputMode> FindUserAppModeRule(
    const AppModeRuleDocument &document, std::string_view process_name);

// Effective mode resolution order:
// 1. If remember_app_mode is enabled and remembered_mode is present -> remembered_mode
// 2. User rule from app_rules.tsv
// 3. Built-in default rule
// 4. std::nullopt (keep current/default mode)
std::optional<AppInputMode> ResolveAppInputMode(
    std::string_view process_name,
    const AppModeRuleDocument &user_rules,
    bool remember_app_mode,
    std::optional<AppInputMode> remembered_mode);

// File persistence helpers for app_rules.tsv (atomic replace on Windows).
bool LoadAppModeRulesFile(const std::filesystem::path &path,
                          AppModeRuleDocument *document,
                          std::string *error_message = nullptr);
bool SaveAppModeRulesFile(const std::filesystem::path &path,
                          const AppModeRuleDocument &document,
                          std::string *error_message = nullptr);

}  // namespace fengyu

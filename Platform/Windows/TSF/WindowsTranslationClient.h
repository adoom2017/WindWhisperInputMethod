#pragma once

#ifdef _WIN32
#include "../Settings/SettingsStore.h"

#include <string>
#include <string_view>
#include <vector>

namespace fengyu {

struct OnlineTranslationResult {
    bool success = false;
    std::vector<std::string> candidates;
    std::wstring error_message;
};

bool IsRestrictedTranslationHostProcess(std::string_view process_name);

OnlineTranslationResult TranslateOnlineSync(
    const TranslationSettings &settings,
    const std::string &api_key,
    const std::string &utf8_text);

OnlineTranslationResult TestOnlineTranslationConnection(
    const TranslationSettings &settings,
    const std::string &api_key);

}  // namespace fengyu
#endif

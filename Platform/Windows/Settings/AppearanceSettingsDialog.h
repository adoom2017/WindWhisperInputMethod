#pragma once

#ifdef _WIN32
#include <windows.h>

#include <string_view>

namespace fengyu {

enum class AppearanceSettingsResult {
    Cancelled = 0,
    Saved = 1,
};

// Displays the modal Win32 settings dialog for candidate appearance (fonts,
// layout, density, corner radius, padding), auto-pair punctuation, per-app
// mode memory, and app-specific input mode rules (app_rules.tsv).
AppearanceSettingsResult ShowAppearanceSettingsDialog(
    HWND owner, std::string_view current_process = {});

}  // namespace fengyu
#endif

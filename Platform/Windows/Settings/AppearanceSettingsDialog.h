#pragma once

#ifdef _WIN32
#include <windows.h>

#include <string_view>

namespace fengyu {

enum class AppearanceSettingsResult {
    Cancelled = 0,
    Saved = 1,
};

// Displays the modal Win32 unified 4-tab settings dialog for input &
// punctuation (schema, traditional, width, punctuation conversions, auto-pair),
// candidate appearance (theme, layout, density, corner radius, padding, fonts),
// per-app mode memory & rules (app_rules.tsv), and multi-device sync directory.
AppearanceSettingsResult ShowAppearanceSettingsDialog(
    HWND owner, std::string_view current_process = {});

}  // namespace fengyu
#endif

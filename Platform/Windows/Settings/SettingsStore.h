#pragma once

#ifdef _WIN32
#include <filesystem>
#include <optional>
#include <string>
#include <string_view>

#include "../CandidateWindow/CandidateLayout.h"
#include "AppModeRules.h"

namespace fengyu {

std::wstring DefaultDataDirectory();
std::wstring CustomSyncDirectory();
bool SetCustomSyncDirectory(const std::wstring &directory);
std::wstring DataDirectory();
bool MigrateSyncData(const std::wstring &from_dir,
                     const std::wstring &to_dir,
                     std::wstring *error_message = nullptr);
std::filesystem::path AppRulesFilePath();

// Returns the normalized lowercase executable basename of the host process
// running this TSF DLL (e.g. "code.exe", "notepad.exe").
std::string CurrentProcessExecutableName();

// UTF-8 <-> UTF-16 helpers for Win32 UI and settings layers.
std::wstring Utf8ToWideString(std::string_view utf8);
std::string WideToUtf8String(std::wstring_view wide);

// General settings persisted in HKCU\Software\WindWhisper\InputMethod.
std::string DeviceId();

std::string ConfiguredSchema();
bool SetConfiguredSchema(std::string_view schema);

bool FullWidth();
bool SetFullWidth(bool value);

bool AsciiPunctuation();
bool SetAsciiPunctuation(bool value);

struct PunctuationSettings {
    bool bracket = true;
    bool angle = true;
    bool backslash = true;
    bool caret = true;
    bool underscore = true;
    bool yuan = false;
};

PunctuationSettings ReadPunctuationSettings();
bool WritePunctuationSettings(const PunctuationSettings &settings);

bool Traditional();
bool SetTraditional(bool value);

bool CandidateLightTheme();
bool SetCandidateLightTheme(bool light);

bool RememberAppMode();
bool SetRememberAppMode(bool value);

bool AutoPairPunctuation();
bool SetAutoPairPunctuation(bool value);

// Per-app remembered input mode persisted across TSF host processes in
// HKCU\Software\WindWhisper\InputMethod\AppModeMemory.
std::optional<AppInputMode> ReadRememberedAppMode(std::string_view process_name);
bool WriteRememberedAppMode(std::string_view process_name, AppInputMode mode);
bool ClearRememberedAppMode(std::string_view process_name);
bool ClearAllRememberedAppModes();

// Candidate window appearance settings.
std::wstring ChineseFont();
bool SetChineseFont(const std::wstring &font_name);

std::wstring EnglishFont();
bool SetEnglishFont(const std::wstring &font_name);

CandidateLayoutDirection CandidateLayout();
bool SetCandidateLayout(CandidateLayoutDirection layout);

CandidateDensity CandidateDensitySetting();
bool SetCandidateDensity(CandidateDensity density);

int CandidateCornerRadius();
bool SetCandidateCornerRadius(int radius);

int CandidatePanelPadding();
bool SetCandidatePanelPadding(int padding);

CandidateAppearance ReadCandidateAppearance();
bool WriteCandidateAppearance(const CandidateAppearance &appearance);

}  // namespace fengyu
#endif

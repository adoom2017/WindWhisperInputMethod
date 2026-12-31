#include "SettingsStore.h"

#ifdef _WIN32
#include <windows.h>
#include <objbase.h>

#include <algorithm>
#include <cstdio>
#include <cwctype>
#include <iterator>
#include <random>
#include <vector>

#include "CustomPhraseStore.h"

namespace fengyu {
namespace {

constexpr wchar_t kSettingsKeyPath[] = L"Software\\WindWhisper\\InputMethod";
constexpr wchar_t kAppMemoryKeyPath[] =
    L"Software\\WindWhisper\\InputMethod\\AppModeMemory";

constexpr wchar_t kDeviceIdValue[] = L"DeviceId";
constexpr wchar_t kSyncDirectoryValue[] = L"SyncDirectory";
constexpr wchar_t kSchemaValue[] = L"Schema";
constexpr wchar_t kFullWidthValue[] = L"CharacterFullWidth";
constexpr wchar_t kAsciiPunctuationValue[] = L"AsciiPunctuation";
constexpr wchar_t kPunctuationBracketValue[] = L"PunctuationBracket";
constexpr wchar_t kPunctuationAngleValue[] = L"PunctuationAngle";
constexpr wchar_t kPunctuationBackslashValue[] = L"PunctuationBackslash";
constexpr wchar_t kPunctuationCaretValue[] = L"PunctuationCaret";
constexpr wchar_t kPunctuationUnderscoreValue[] = L"PunctuationUnderscore";
constexpr wchar_t kPunctuationYuanValue[] = L"PunctuationYuan";
constexpr wchar_t kTraditionalValue[] = L"Traditional";
constexpr wchar_t kCandidateLightThemeValue[] = L"CandidateLightTheme";
constexpr wchar_t kRememberAppModeValue[] = L"RememberAppMode";
constexpr wchar_t kAutoPairPunctuationValue[] = L"AutoPairPunctuation";
constexpr wchar_t kChineseFontValue[] = L"CandidateChineseFont";
constexpr wchar_t kEnglishFontValue[] = L"CandidateEnglishFont";
constexpr wchar_t kCandidateLayoutValue[] = L"CandidateLayout";
constexpr wchar_t kCandidateDensityValue[] = L"CandidateDensity";
constexpr wchar_t kCandidateCornerRadiusValue[] = L"CandidateCornerRadius";
constexpr wchar_t kCandidatePanelPaddingValue[] = L"CandidatePanelPadding";
constexpr wchar_t kTranslationShowEnglishGlossValue[] =
    L"TranslationShowEnglishGloss";
constexpr wchar_t kTranslationShowPhoneticValue[] = L"TranslationShowPhonetic";
constexpr wchar_t kTranslationCandidateEnabledValue[] =
    L"TranslationCandidateEnabled";
constexpr wchar_t kTranslationTargetLanguageValue[] =
    L"TranslationTargetLanguage";
constexpr wchar_t kTranslationOnlineProviderValue[] =
    L"TranslationOnlineProvider";
constexpr wchar_t kTranslationOpenAIEndpointValue[] =
    L"TranslationOpenAIEndpoint";
constexpr wchar_t kTranslationOpenAIModelValue[] = L"TranslationOpenAIModel";
constexpr wchar_t kTranslationDeepLEndpointValue[] =
    L"TranslationDeepLEndpoint";

bool ReadDword(const wchar_t *subkey, const wchar_t *name, DWORD *out) {
    if (!out) return false;
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, subkey, 0, KEY_READ, &key) !=
        ERROR_SUCCESS) {
        return false;
    }
    DWORD value = 0;
    DWORD type = 0;
    DWORD bytes = sizeof(value);
    const LONG result = RegQueryValueExW(
        key, name, nullptr, &type, reinterpret_cast<BYTE *>(&value), &bytes);
    RegCloseKey(key);
    if (result != ERROR_SUCCESS || type != REG_DWORD || bytes != sizeof(value)) {
        return false;
    }
    *out = value;
    return true;
}

bool WriteDword(const wchar_t *subkey, const wchar_t *name, DWORD value) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, subkey, 0, nullptr, 0, KEY_WRITE,
                        nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const LONG result = RegSetValueExW(
        key, name, 0, REG_DWORD, reinterpret_cast<const BYTE *>(&value),
        sizeof(value));
    RegCloseKey(key);
    return result == ERROR_SUCCESS;
}

std::optional<std::wstring> ReadString(const wchar_t *subkey,
                                       const wchar_t *name) {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, subkey, 0, KEY_READ, &key) !=
        ERROR_SUCCESS) {
        return std::nullopt;
    }
    DWORD type = 0;
    DWORD bytes = 0;
    LONG result = RegQueryValueExW(key, name, nullptr, &type, nullptr, &bytes);
    if (result != ERROR_SUCCESS || type != REG_SZ || bytes == 0 ||
        bytes > 65536) {
        RegCloseKey(key);
        return std::nullopt;
    }
    std::vector<wchar_t> buffer(bytes / sizeof(wchar_t) + 1, L'\0');
    result = RegQueryValueExW(key, name, nullptr, &type,
                              reinterpret_cast<BYTE *>(buffer.data()), &bytes);
    RegCloseKey(key);
    if (result != ERROR_SUCCESS || type != REG_SZ) {
        return std::nullopt;
    }
    std::wstring value(buffer.data());
    if (value.empty()) return std::nullopt;
    return value;
}

bool WriteString(const wchar_t *subkey, const wchar_t *name,
                 const std::wstring &value) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, subkey, 0, nullptr, 0, KEY_WRITE,
                        nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const DWORD bytes =
        static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t));
    const LONG result = RegSetValueExW(
        key, name, 0, REG_SZ, reinterpret_cast<const BYTE *>(value.c_str()),
        bytes);
    RegCloseKey(key);
    return result == ERROR_SUCCESS;
}

std::wstring TrimWide(std::wstring value) {
    while (!value.empty() &&
           (value.front() == L' ' || value.front() == L'\t' ||
            value.front() == L'\r' || value.front() == L'\n')) {
        value.erase(value.begin());
    }
    while (!value.empty() &&
           (value.back() == L' ' || value.back() == L'\t' ||
            value.back() == L'\r' || value.back() == L'\n')) {
        value.pop_back();
    }
    return value;
}

}  // namespace

std::wstring DefaultDataDirectory() {
    wchar_t local_app_data[32768]{};
    const DWORD length = GetEnvironmentVariableW(
        L"LOCALAPPDATA", local_app_data,
        static_cast<DWORD>(std::size(local_app_data)));
    if (length == 0 || length >= std::size(local_app_data)) return {};
    return std::wstring(local_app_data, length) + L"\\WindWhisper\\InputMethod";
}

std::wstring CustomSyncDirectory() {
    if (const auto value = ReadString(kSettingsKeyPath, kSyncDirectoryValue)) {
        return TrimWide(*value);
    }
    return {};
}

bool SetCustomSyncDirectory(const std::wstring &directory) {
    const std::wstring trimmed = TrimWide(directory);
    if (trimmed.empty()) {
        HKEY key = nullptr;
        if (RegOpenKeyExW(HKEY_CURRENT_USER, kSettingsKeyPath, 0, KEY_SET_VALUE,
                          &key) != ERROR_SUCCESS) {
            return true;
        }
        const LONG res = RegDeleteValueW(key, kSyncDirectoryValue);
        RegCloseKey(key);
        return res == ERROR_SUCCESS || res == ERROR_FILE_NOT_FOUND;
    }
    return WriteString(kSettingsKeyPath, kSyncDirectoryValue, trimmed);
}

std::wstring DataDirectory() {
    const std::wstring custom = CustomSyncDirectory();
    if (!custom.empty()) return custom;
    return DefaultDataDirectory();
}

namespace {

std::wstring NormalizeComparePath(const std::wstring &raw) {
    std::error_code ec;
    std::filesystem::path p = std::filesystem::weakly_canonical(std::filesystem::path(raw), ec);
    std::wstring s = (ec ? std::filesystem::path(raw).lexically_normal() : p).wstring();
    while (!s.empty() && (s.back() == L'\\' || s.back() == L'/')) s.pop_back();
    std::transform(s.begin(), s.end(), s.begin(), [](wchar_t ch) {
        return static_cast<wchar_t>(std::towlower(ch));
    });
    return s;
}

bool StartsWithWide(std::wstring_view s, std::wstring_view prefix) {
    return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

bool EndsWithWide(std::wstring_view s, std::wstring_view suffix) {
    return s.size() >= suffix.size() &&
           s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

}  // namespace

bool MigrateSyncData(const std::wstring &from_dir,
                     const std::wstring &to_dir,
                     std::wstring *error_message) {
    if (from_dir.empty() || to_dir.empty()) return true;
    if (NormalizeComparePath(from_dir) == NormalizeComparePath(to_dir)) return true;

    const std::filesystem::path src(from_dir);
    const std::filesystem::path dst(to_dir);
    std::error_code ec;
    if (!std::filesystem::exists(src, ec) || ec) return true;
    std::filesystem::create_directories(dst, ec);
    if (ec) {
        if (error_message) *error_message = L"无法创建目标同步目录。";
        return false;
    }

    for (const auto &entry : std::filesystem::directory_iterator(src, ec)) {
        if (ec) break;
        if (!entry.is_regular_file(ec)) continue;
        const std::wstring name = entry.path().filename().wstring();
        const bool is_freq = name == L"user_frequency.tsv" ||
                             (StartsWithWide(name, L"user_frequency.") &&
                              EndsWithWide(name, L".tsv"));
        const bool is_rules = name == L"app_rules.tsv";
        if (!is_freq && !is_rules) continue;
        const std::filesystem::path target = dst / name;
        if (!std::filesystem::exists(target, ec)) {
            std::filesystem::copy_file(entry.path(), target, ec);
        }
    }

    const std::filesystem::path src_custom = src / L"custom_words.tsv";
    const std::filesystem::path dst_custom = dst / L"custom_words.tsv";
    if (std::filesystem::exists(src_custom, ec)) {
        if (!std::filesystem::exists(dst_custom, ec)) {
            std::filesystem::copy_file(src_custom, dst_custom, ec);
        } else {
            const std::filesystem::path temp_conflict =
                dst / L"custom_words-local-migration.tsv";
            std::filesystem::copy_file(
                src_custom, temp_conflict,
                std::filesystem::copy_options::overwrite_existing, ec);
            if (!ec) {
                CustomPhraseDocument merged;
                LoadCustomPhrases(dst_custom, &merged, error_message);
            }
        }
    }
    return true;
}

std::filesystem::path AppRulesFilePath() {
    const std::wstring dir = DataDirectory();
    if (dir.empty()) return {};
    return std::filesystem::path(dir) / L"app_rules.tsv";
}

std::wstring Utf8ToWideString(std::string_view utf8) {
    if (utf8.empty()) return {};
    const int needed = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
        static_cast<int>(utf8.size()), nullptr, 0);
    if (needed <= 0) return {};
    std::wstring result(static_cast<size_t>(needed), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                            static_cast<int>(utf8.size()), result.data(),
                            needed) != needed) {
        return {};
    }
    return result;
}

std::string WideToUtf8String(std::wstring_view wide) {
    if (wide.empty()) return {};
    const int needed = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(),
        static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string result(static_cast<size_t>(needed), '\0');
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(),
                            static_cast<int>(wide.size()), result.data(),
                            needed, nullptr, nullptr) != needed) {
        return {};
    }
    return result;
}

std::string CurrentProcessExecutableName() {
    wchar_t buffer[32768]{};
    DWORD length = GetModuleFileNameW(
        nullptr, buffer, static_cast<DWORD>(std::size(buffer)));
    if (length == 0 || length >= std::size(buffer)) {
        length = static_cast<DWORD>(std::size(buffer));
        if (!QueryFullProcessImageNameW(GetCurrentProcess(), 0, buffer,
                                        &length) ||
            length == 0) {
            return {};
        }
    }
    const std::string utf8 = WideToUtf8String(std::wstring_view(buffer, length));
    return NormalizeProcessName(utf8);
}

std::string DeviceId() {
    if (const auto existing = ReadString(kSettingsKeyPath, kDeviceIdValue)) {
        std::string utf8 = WideToUtf8String(*existing);
        if (!utf8.empty()) return utf8;
    }
    uint32_t token = 0;
    GUID guid{};
    if (SUCCEEDED(CoCreateGuid(&guid))) {
        token = static_cast<uint32_t>(guid.Data1);
    } else {
        std::random_device rd;
        token = rd();
    }
    char buf[16]{};
    std::snprintf(buf, sizeof(buf), "win-%08x", token);
    std::string generated(buf);
    WriteString(kSettingsKeyPath, kDeviceIdValue, Utf8ToWideString(generated));
    return generated;
}

std::string ConfiguredSchema() {
    if (const auto stored = ReadString(kSettingsKeyPath, kSchemaValue)) {
        const std::wstring trimmed = TrimWide(*stored);
        if (trimmed == L"flypyPhonetic") return "flypyPhonetic";
        if (trimmed == L"fullPinyin") return "fullPinyin";
        if (trimmed == L"flypyShape") return "flypyShape";
    }
    return "flypyShape";
}

bool SetConfiguredSchema(std::string_view schema) {
    if (schema != "flypyShape" && schema != "flypyPhonetic" &&
        schema != "fullPinyin") {
        return false;
    }
    return WriteString(kSettingsKeyPath, kSchemaValue, Utf8ToWideString(schema));
}

bool FullWidth() {
    DWORD value = 0;
    return ReadDword(kSettingsKeyPath, kFullWidthValue, &value) && value != 0;
}

bool SetFullWidth(bool value) {
    return WriteDword(kSettingsKeyPath, kFullWidthValue, value ? 1u : 0u);
}

bool AsciiPunctuation() {
    DWORD value = 0;
    return ReadDword(kSettingsKeyPath, kAsciiPunctuationValue, &value) &&
           value != 0;
}

bool SetAsciiPunctuation(bool value) {
    return WriteDword(kSettingsKeyPath, kAsciiPunctuationValue,
                      value ? 1u : 0u);
}

PunctuationSettings ReadPunctuationSettings() {
    PunctuationSettings settings;
    DWORD value = 0;
    if (ReadDword(kSettingsKeyPath, kPunctuationBracketValue, &value)) {
        settings.bracket = value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kPunctuationAngleValue, &value)) {
        settings.angle = value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kPunctuationBackslashValue, &value)) {
        settings.backslash = value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kPunctuationCaretValue, &value)) {
        settings.caret = value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kPunctuationUnderscoreValue, &value)) {
        settings.underscore = value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kPunctuationYuanValue, &value)) {
        settings.yuan = value != 0;
    }
    return settings;
}

bool WritePunctuationSettings(const PunctuationSettings &settings) {
    bool ok = true;
    ok = WriteDword(kSettingsKeyPath, kPunctuationBracketValue,
                    settings.bracket ? 1u : 0u) && ok;
    ok = WriteDword(kSettingsKeyPath, kPunctuationAngleValue,
                    settings.angle ? 1u : 0u) && ok;
    ok = WriteDword(kSettingsKeyPath, kPunctuationBackslashValue,
                    settings.backslash ? 1u : 0u) && ok;
    ok = WriteDword(kSettingsKeyPath, kPunctuationCaretValue,
                    settings.caret ? 1u : 0u) && ok;
    ok = WriteDword(kSettingsKeyPath, kPunctuationUnderscoreValue,
                    settings.underscore ? 1u : 0u) && ok;
    ok = WriteDword(kSettingsKeyPath, kPunctuationYuanValue,
                    settings.yuan ? 1u : 0u) && ok;
    return ok;
}

bool Traditional() {
    DWORD value = 0;
    return ReadDword(kSettingsKeyPath, kTraditionalValue, &value) && value != 0;
}

bool SetTraditional(bool value) {
    return WriteDword(kSettingsKeyPath, kTraditionalValue, value ? 1u : 0u);
}

bool CandidateLightTheme() {
    DWORD value = 0;
    return ReadDword(kSettingsKeyPath, kCandidateLightThemeValue, &value) &&
           value != 0;
}

bool SetCandidateLightTheme(bool light) {
    return WriteDword(kSettingsKeyPath, kCandidateLightThemeValue,
                      light ? 1u : 0u);
}

bool RememberAppMode() {
    DWORD value = 1;
    if (!ReadDword(kSettingsKeyPath, kRememberAppModeValue, &value)) {
        return true;
    }
    return value != 0;
}

bool SetRememberAppMode(bool value) {
    return WriteDword(kSettingsKeyPath, kRememberAppModeValue, value ? 1u : 0u);
}

bool AutoPairPunctuation() {
    DWORD value = 0;
    return ReadDword(kSettingsKeyPath, kAutoPairPunctuationValue, &value) &&
           value != 0;
}

bool SetAutoPairPunctuation(bool value) {
    return WriteDword(kSettingsKeyPath, kAutoPairPunctuationValue,
                      value ? 1u : 0u);
}

std::optional<AppInputMode> ReadRememberedAppMode(
    std::string_view process_name) {
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return std::nullopt;
    const std::wstring wide_name = Utf8ToWideString(normalized);
    if (wide_name.empty()) return std::nullopt;
    DWORD value = 0;
    if (!ReadDword(kAppMemoryKeyPath, wide_name.c_str(), &value)) {
        return std::nullopt;
    }
    return value != 0 ? AppInputMode::Ascii : AppInputMode::Chinese;
}

bool WriteRememberedAppMode(std::string_view process_name, AppInputMode mode) {
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return false;
    const std::wstring wide_name = Utf8ToWideString(normalized);
    if (wide_name.empty()) return false;
    return WriteDword(kAppMemoryKeyPath, wide_name.c_str(),
                      mode == AppInputMode::Ascii ? 1u : 0u);
}

bool ClearRememberedAppMode(std::string_view process_name) {
    const std::string normalized = NormalizeProcessName(process_name);
    if (normalized.empty()) return false;
    const std::wstring wide_name = Utf8ToWideString(normalized);
    if (wide_name.empty()) return false;
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kAppMemoryKeyPath, 0, KEY_SET_VALUE,
                      &key) != ERROR_SUCCESS) {
        return true;
    }
    const LONG result = RegDeleteValueW(key, wide_name.c_str());
    RegCloseKey(key);
    return result == ERROR_SUCCESS || result == ERROR_FILE_NOT_FOUND;
}

bool ClearAllRememberedAppModes() {
    const LONG result = RegDeleteTreeW(HKEY_CURRENT_USER, kAppMemoryKeyPath);
    return result == ERROR_SUCCESS || result == ERROR_FILE_NOT_FOUND;
}

std::wstring ChineseFont() {
    if (auto stored = ReadString(kSettingsKeyPath, kChineseFontValue)) {
        std::wstring trimmed = TrimWide(*stored);
        if (!trimmed.empty()) return trimmed;
    }
    return L"Microsoft YaHei UI";
}

bool SetChineseFont(const std::wstring &font_name) {
    std::wstring trimmed = TrimWide(font_name);
    if (trimmed.empty()) trimmed = L"Microsoft YaHei UI";
    return WriteString(kSettingsKeyPath, kChineseFontValue, trimmed);
}

std::wstring EnglishFont() {
    if (auto stored = ReadString(kSettingsKeyPath, kEnglishFontValue)) {
        std::wstring trimmed = TrimWide(*stored);
        if (!trimmed.empty()) return trimmed;
    }
    return L"Segoe UI";
}

bool SetEnglishFont(const std::wstring &font_name) {
    std::wstring trimmed = TrimWide(font_name);
    if (trimmed.empty()) trimmed = L"Segoe UI";
    return WriteString(kSettingsKeyPath, kEnglishFontValue, trimmed);
}

CandidateLayoutDirection CandidateLayout() {
    DWORD value = 0;
    if (!ReadDword(kSettingsKeyPath, kCandidateLayoutValue, &value)) {
        return CandidateLayoutDirection::Horizontal;
    }
    return value == 1 ? CandidateLayoutDirection::Vertical
                      : CandidateLayoutDirection::Horizontal;
}

bool SetCandidateLayout(CandidateLayoutDirection layout) {
    return WriteDword(kSettingsKeyPath, kCandidateLayoutValue,
                      layout == CandidateLayoutDirection::Vertical ? 1u : 0u);
}

CandidateDensity CandidateDensitySetting() {
    DWORD value = 1;
    if (!ReadDword(kSettingsKeyPath, kCandidateDensityValue, &value)) {
        return CandidateDensity::Standard;
    }
    if (value == 0) return CandidateDensity::Compact;
    if (value == 2) return CandidateDensity::Relaxed;
    return CandidateDensity::Standard;
}

bool SetCandidateDensity(CandidateDensity density) {
    DWORD stored = 1;
    if (density == CandidateDensity::Compact) stored = 0;
    else if (density == CandidateDensity::Relaxed) stored = 2;
    return WriteDword(kSettingsKeyPath, kCandidateDensityValue, stored);
}

int CandidateCornerRadius() {
    DWORD value = static_cast<DWORD>(kDefaultCornerRadius);
    if (!ReadDword(kSettingsKeyPath, kCandidateCornerRadiusValue, &value)) {
        return kDefaultCornerRadius;
    }
    return ClampCornerRadius(static_cast<int>(value));
}

bool SetCandidateCornerRadius(int radius) {
    return WriteDword(kSettingsKeyPath, kCandidateCornerRadiusValue,
                      static_cast<DWORD>(ClampCornerRadius(radius)));
}

int CandidatePanelPadding() {
    DWORD value = static_cast<DWORD>(kDefaultPanelPadding);
    if (!ReadDword(kSettingsKeyPath, kCandidatePanelPaddingValue, &value)) {
        return kDefaultPanelPadding;
    }
    return ClampPanelPadding(static_cast<int>(value));
}

bool SetCandidatePanelPadding(int padding) {
    return WriteDword(kSettingsKeyPath, kCandidatePanelPaddingValue,
                      static_cast<DWORD>(ClampPanelPadding(padding)));
}

CandidateAppearance ReadCandidateAppearance() {
    CandidateAppearance appearance;
    appearance.chinese_font = ChineseFont();
    appearance.english_font = EnglishFont();
    appearance.layout = CandidateLayout();
    appearance.density = CandidateDensitySetting();
    appearance.corner_radius = CandidateCornerRadius();
    appearance.panel_padding = CandidatePanelPadding();
    return NormalizeCandidateAppearance(std::move(appearance));
}

bool WriteCandidateAppearance(const CandidateAppearance &raw) {
    const CandidateAppearance appearance = NormalizeCandidateAppearance(raw);
    bool ok = true;
    ok = SetChineseFont(appearance.chinese_font) && ok;
    ok = SetEnglishFont(appearance.english_font) && ok;
    ok = SetCandidateLayout(appearance.layout) && ok;
    ok = SetCandidateDensity(appearance.density) && ok;
    ok = SetCandidateCornerRadius(appearance.corner_radius) && ok;
    ok = SetCandidatePanelPadding(appearance.panel_padding) && ok;
    return ok;
}

std::string TranslationTargetLanguageCode(TranslationTargetLanguage language) {
    switch (language) {
    case TranslationTargetLanguage::Japanese:
        return "ja";
    case TranslationTargetLanguage::Korean:
        return "ko";
    case TranslationTargetLanguage::French:
        return "fr";
    case TranslationTargetLanguage::German:
        return "de";
    case TranslationTargetLanguage::Spanish:
        return "es";
    case TranslationTargetLanguage::Russian:
        return "ru";
    case TranslationTargetLanguage::English:
    default:
        return "en";
    }
}

TranslationTargetLanguage TranslationTargetLanguageFromCode(
    std::string_view code) {
    if (code == "ja") return TranslationTargetLanguage::Japanese;
    if (code == "ko") return TranslationTargetLanguage::Korean;
    if (code == "fr") return TranslationTargetLanguage::French;
    if (code == "de") return TranslationTargetLanguage::German;
    if (code == "es") return TranslationTargetLanguage::Spanish;
    if (code == "ru") return TranslationTargetLanguage::Russian;
    return TranslationTargetLanguage::English;
}

std::string OnlineTranslationProviderCode(OnlineTranslationProvider provider) {
    switch (provider) {
    case OnlineTranslationProvider::OpenAI:
        return "openai";
    case OnlineTranslationProvider::DeepL:
        return "deepl";
    case OnlineTranslationProvider::None:
    default:
        return "none";
    }
}

OnlineTranslationProvider OnlineTranslationProviderFromCode(
    std::string_view code) {
    if (code == "openai" || code == "openAI") {
        return OnlineTranslationProvider::OpenAI;
    }
    if (code == "deepl" || code == "deepL") {
        return OnlineTranslationProvider::DeepL;
    }
    return OnlineTranslationProvider::None;
}

TranslationSettings ReadTranslationSettings() {
    TranslationSettings settings;
    DWORD dword_value = 0;
    if (ReadDword(kSettingsKeyPath, kTranslationShowEnglishGlossValue,
                  &dword_value)) {
        settings.show_english_gloss = dword_value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kTranslationShowPhoneticValue,
                  &dword_value)) {
        settings.show_phonetic = dword_value != 0;
    }
    if (ReadDword(kSettingsKeyPath, kTranslationCandidateEnabledValue,
                  &dword_value)) {
        settings.candidate_translation_enabled = dword_value != 0;
    }
    if (const auto raw =
            ReadString(kSettingsKeyPath, kTranslationTargetLanguageValue)) {
        settings.target_language = TranslationTargetLanguageFromCode(
            WideToUtf8String(TrimWide(*raw)));
    }
    if (const auto raw =
            ReadString(kSettingsKeyPath, kTranslationOnlineProviderValue)) {
        settings.online_provider = OnlineTranslationProviderFromCode(
            WideToUtf8String(TrimWide(*raw)));
    }
    if (const auto raw =
            ReadString(kSettingsKeyPath, kTranslationOpenAIEndpointValue)) {
        const std::wstring trimmed = TrimWide(*raw);
        if (!trimmed.empty()) settings.open_ai_endpoint = trimmed;
    }
    if (const auto raw =
            ReadString(kSettingsKeyPath, kTranslationOpenAIModelValue)) {
        const std::wstring trimmed = TrimWide(*raw);
        if (!trimmed.empty()) settings.open_ai_model = trimmed;
    }
    if (const auto raw =
            ReadString(kSettingsKeyPath, kTranslationDeepLEndpointValue)) {
        const std::wstring trimmed = TrimWide(*raw);
        if (!trimmed.empty()) settings.deep_l_endpoint = trimmed;
    }
    return settings;
}

bool WriteTranslationSettings(const TranslationSettings &settings) {
    const TranslationSettings defaults;
    std::wstring open_ai_endpoint = TrimWide(settings.open_ai_endpoint);
    if (open_ai_endpoint.empty()) open_ai_endpoint = defaults.open_ai_endpoint;
    std::wstring open_ai_model = TrimWide(settings.open_ai_model);
    if (open_ai_model.empty()) open_ai_model = defaults.open_ai_model;
    std::wstring deep_l_endpoint = TrimWide(settings.deep_l_endpoint);
    if (deep_l_endpoint.empty()) deep_l_endpoint = defaults.deep_l_endpoint;

    bool ok = true;
    ok = WriteDword(kSettingsKeyPath, kTranslationShowEnglishGlossValue,
                    settings.show_english_gloss ? 1u : 0u) &&
         ok;
    ok = WriteDword(kSettingsKeyPath, kTranslationShowPhoneticValue,
                    settings.show_phonetic ? 1u : 0u) &&
         ok;
    ok = WriteDword(kSettingsKeyPath, kTranslationCandidateEnabledValue,
                    settings.candidate_translation_enabled ? 1u : 0u) &&
         ok;
    ok = WriteString(kSettingsKeyPath, kTranslationTargetLanguageValue,
                     Utf8ToWideString(
                         TranslationTargetLanguageCode(settings.target_language))) &&
         ok;
    ok = WriteString(kSettingsKeyPath, kTranslationOnlineProviderValue,
                     Utf8ToWideString(
                         OnlineTranslationProviderCode(settings.online_provider))) &&
         ok;
    ok = WriteString(kSettingsKeyPath, kTranslationOpenAIEndpointValue,
                     open_ai_endpoint) &&
         ok;
    ok = WriteString(kSettingsKeyPath, kTranslationOpenAIModelValue,
                     open_ai_model) &&
         ok;
    ok = WriteString(kSettingsKeyPath, kTranslationDeepLEndpointValue,
                     deep_l_endpoint) &&
         ok;
    return ok;
}

std::filesystem::path TranslationSecretFilePath() {
    // Always keep API secrets in local AppData rather than DataDirectory(),
    // which may point at a cloud-synced or shared directory.
    const std::wstring dir = DefaultDataDirectory();
    if (dir.empty()) return {};
    return std::filesystem::path(dir) / L"translation_secret.bin";
}

}  // namespace fengyu
#endif

#include "AppearanceSettingsDialog.h"

#ifdef _WIN32
#include <commctrl.h>
#include <commdlg.h>
#include <shobjidl.h>
#include <uxtheme.h>

#include <algorithm>
#include <charconv>
#include <cstdint>
#include <cwchar>
#include <iterator>
#include <string>
#include <vector>

#include "../CandidateWindow/CandidateLayout.h"
#include "../TSF/WindowsTranslationClient.h"
#include "AppModeRules.h"
#include "SettingsStore.h"

#ifdef min
#undef min
#endif
#ifdef max
#undef max
#endif

namespace fengyu {
namespace {

constexpr wchar_t kDialogClass[] = L"WindWhisperAppearanceSettingsDialog";
constexpr WORD kCommonControlsManifest = 3;  // IDR_FENGYU_COMMON_CONTROLS

constexpr int kClientWidth = 740;
constexpr int kClientHeight = 560;
constexpr int kMargin = 16;

constexpr int kTabControl = 2000;

// Tab 0: Input & Punctuation
constexpr int kSchemaCombo = 2101;
constexpr int kScriptCombo = 2102;
constexpr int kWidthCombo = 2103;
constexpr int kPunctModeCombo = 2104;
constexpr int kAutoPairCheck = 2105;
constexpr int kPunctBracketCheck = 2106;
constexpr int kPunctAngleCheck = 2107;
constexpr int kPunctBackslashCheck = 2108;
constexpr int kPunctCaretCheck = 2109;
constexpr int kPunctUnderscoreCheck = 2110;
constexpr int kPunctYuanCheck = 2111;

// Tab 1: Appearance & Layout
constexpr int kThemeCombo = 2000 + 1;
constexpr int kChineseFontCombo = 2002;
constexpr int kChineseFontPick = 2003;
constexpr int kEnglishFontCombo = 2004;
constexpr int kEnglishFontPick = 2005;
constexpr int kLayoutCombo = 2006;
constexpr int kDensityCombo = 2007;
constexpr int kCornerRadiusEdit = 2008;
constexpr int kPanelPaddingEdit = 2009;

// Tab 2: App Rules
constexpr int kRememberAppCheck = 2010;
constexpr int kRulesList = 2020;
constexpr int kRuleProcessEdit = 2021;
constexpr int kRuleCurrentAppBtn = 2022;
constexpr int kRuleModeCombo = 2023;
constexpr int kRuleAddUpdateBtn = 2024;
constexpr int kRuleDeleteBtn = 2025;

// Tab 3: Data Sync
constexpr int kSyncDirEdit = 2026;
constexpr int kSyncDirPickBtn = 2027;
constexpr int kSyncDirResetBtn = 2028;

// Tab 4: Translation
constexpr int kTransShowGlossCheck = 2040;
constexpr int kTransShowPhoneticCheck = 2041;
constexpr int kTransCtrlEnterCheck = 2042;
constexpr int kTransTargetLangCombo = 2043;
constexpr int kTransProviderCombo = 2044;
constexpr int kTransEndpointEdit = 2045;
constexpr int kTransModelEdit = 2046;
constexpr int kTransApiKeyEdit = 2047;
constexpr int kTransTestBtn = 2048;
constexpr UINT kMsgTransTestResult = WM_APP + 102;

// Shared footer controls
constexpr int kResetDefaultsBtn = 2030;
constexpr int kSaveBtn = 2031;
constexpr int kCancelBtn = 2032;
constexpr int kStatusLabel = 2033;

struct RuleDisplayRow {
    std::string process_name;
    AppInputMode mode = AppInputMode::Chinese;
    bool is_user_rule = false;
};

struct DialogState {
    std::string current_process;
    AppModeRuleDocument rules_doc;
    std::vector<RuleDisplayRow> display_rows;

    std::string schema = "flypyShape";
    bool traditional = false;
    bool full_width = false;
    bool ascii_punctuation = false;
    bool auto_pair = false;
    PunctuationSettings punctuation;

    bool light_theme = false;
    CandidateAppearance appearance;

    bool remember_app = true;
    std::wstring initial_sync_dir;
    std::wstring sync_dir;

    TranslationSettings translation;
    std::string translation_api_key;
    uint64_t translation_test_seq = 0;

    HWND window = nullptr;
    HWND tab = nullptr;
    std::vector<HWND> tab_controls[5];
    int active_tab = 0;

    // Tab 0
    HWND schema_combo = nullptr;
    HWND script_combo = nullptr;
    HWND width_combo = nullptr;
    HWND punct_mode_combo = nullptr;
    HWND auto_pair_check = nullptr;
    HWND punct_bracket_check = nullptr;
    HWND punct_angle_check = nullptr;
    HWND punct_backslash_check = nullptr;
    HWND punct_caret_check = nullptr;
    HWND punct_underscore_check = nullptr;
    HWND punct_yuan_check = nullptr;

    // Tab 1
    HWND theme_combo = nullptr;
    HWND chinese_font = nullptr;
    HWND english_font = nullptr;
    HWND layout = nullptr;
    HWND density = nullptr;
    HWND corner_radius = nullptr;
    HWND panel_padding = nullptr;

    // Tab 2
    HWND remember_app_check = nullptr;
    HWND rules_list = nullptr;
    HWND rule_process = nullptr;
    HWND rule_mode = nullptr;
    HWND rule_delete = nullptr;

    // Tab 3
    HWND sync_dir_edit = nullptr;

    // Tab 4
    HWND trans_show_gloss = nullptr;
    HWND trans_show_phonetic = nullptr;
    HWND trans_ctrl_enter = nullptr;
    HWND trans_target_lang = nullptr;
    HWND trans_provider = nullptr;
    HWND trans_endpoint = nullptr;
    HWND trans_model = nullptr;
    HWND trans_api_key = nullptr;
    HWND trans_test_btn = nullptr;
    bool updating_translation_ui = false;

    // Footer
    HWND status = nullptr;

    HFONT font = nullptr;
    HFONT heading_font = nullptr;
    UINT dpi = 96;
    bool status_error = false;
    AppearanceSettingsResult result = AppearanceSettingsResult::Cancelled;

    ~DialogState() {
        if (heading_font) DeleteObject(heading_font);
        if (font) DeleteObject(font);
    }
};

int Scale(UINT dpi, int px) {
    return MulDiv(px, static_cast<int>(dpi), 96);
}

HWND AddTabControl(DialogState *state, int tab_index, HWND control) {
    if (state && tab_index >= 0 && tab_index < 5 && control) {
        state->tab_controls[tab_index].push_back(control);
    }
    return control;
}

void ShowTab(DialogState *state, int tab_index) {
    if (!state || tab_index < 0 || tab_index >= 5) return;
    state->active_tab = tab_index;
    for (int i = 0; i < 5; ++i) {
        const int cmd = (i == tab_index) ? SW_SHOW : SW_HIDE;
        for (HWND ctrl : state->tab_controls[i]) {
            ShowWindow(ctrl, cmd);
        }
    }
}

std::wstring ControlText(HWND control) {
    if (!control) return {};
    const int length = GetWindowTextLengthW(control);
    std::wstring value(static_cast<size_t>(length) + 1, L'\0');
    if (length > 0) GetWindowTextW(control, value.data(), length + 1);
    value.resize(static_cast<size_t>(length));
    return value;
}

struct TransTestResultPayload {
    uint64_t seq = 0;
    OnlineTranslationResult result;
};

struct TransTestThreadParams {
    HWND window = nullptr;
    TranslationSettings settings;
    std::string api_key;
    uint64_t seq = 0;
};

DWORD WINAPI RunTransTestThread(LPVOID raw_param) {
    HMODULE module = nullptr;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                       reinterpret_cast<LPCWSTR>(&RunTransTestThread),
                       &module);
    {
        std::unique_ptr<TransTestThreadParams> params(
            static_cast<TransTestThreadParams *>(raw_param));
        if (params) {
            OnlineTranslationResult res = TestOnlineTranslationConnection(
                params->settings, params->api_key);
            auto *payload =
                new TransTestResultPayload{params->seq, std::move(res)};
            if (!IsWindow(params->window) ||
                !PostMessageW(params->window, kMsgTransTestResult, 0,
                              reinterpret_cast<LPARAM>(payload))) {
                delete payload;
            }
        }
    }
    if (module) {
        FreeLibraryAndExitThread(module, 0);
    }
    return 0;
}

void UpdateTranslationProviderUi(DialogState *state) {
    if (!state || !state->trans_provider) return;
    state->updating_translation_ui = true;
    const auto provider = state->translation.online_provider;
    const BOOL online_enabled =
        provider != OnlineTranslationProvider::None ? TRUE : FALSE;
    const BOOL is_openai =
        provider == OnlineTranslationProvider::OpenAI ? TRUE : FALSE;

    if (state->trans_endpoint) {
        const std::wstring endpoint =
            provider == OnlineTranslationProvider::DeepL
                ? state->translation.deep_l_endpoint
                : state->translation.open_ai_endpoint;
        SetWindowTextW(state->trans_endpoint, endpoint.c_str());
        EnableWindow(state->trans_endpoint, online_enabled);
    }
    if (state->trans_model) {
        SetWindowTextW(state->trans_model,
                       state->translation.open_ai_model.c_str());
        EnableWindow(state->trans_model, is_openai);
    }
    if (state->trans_api_key) {
        EnableWindow(state->trans_api_key, online_enabled);
    }
    if (state->trans_test_btn) {
        EnableWindow(state->trans_test_btn, online_enabled);
    }
    state->updating_translation_ui = false;
}

void CaptureTranslationControlsToState(DialogState *state) {
    if (!state || state->updating_translation_ui) return;
    if (state->trans_show_gloss) {
        state->translation.show_english_gloss =
            SendMessageW(state->trans_show_gloss, BM_GETCHECK, 0, 0) ==
            BST_CHECKED;
    }
    if (state->trans_show_phonetic) {
        state->translation.show_phonetic =
            SendMessageW(state->trans_show_phonetic, BM_GETCHECK, 0, 0) ==
            BST_CHECKED;
    }
    if (state->trans_ctrl_enter) {
        state->translation.candidate_translation_enabled =
            SendMessageW(state->trans_ctrl_enter, BM_GETCHECK, 0, 0) ==
            BST_CHECKED;
    }
    if (state->trans_target_lang) {
        const LRESULT lang_sel =
            SendMessageW(state->trans_target_lang, CB_GETCURSEL, 0, 0);
        if (lang_sel >= 0 && lang_sel <= 6) {
            state->translation.target_language =
                static_cast<TranslationTargetLanguage>(lang_sel);
        }
    }
    // Save edits against the currently active provider before switching.
    if (state->trans_endpoint) {
        const std::wstring ep = ControlText(state->trans_endpoint);
        if (state->translation.online_provider ==
            OnlineTranslationProvider::DeepL) {
            state->translation.deep_l_endpoint = ep;
        } else if (state->translation.online_provider ==
                   OnlineTranslationProvider::OpenAI) {
            state->translation.open_ai_endpoint = ep;
        }
    }
    if (state->trans_model && state->translation.online_provider ==
                                  OnlineTranslationProvider::OpenAI) {
        state->translation.open_ai_model = ControlText(state->trans_model);
    }
    if (state->trans_api_key) {
        state->translation_api_key =
            WideToUtf8String(ControlText(state->trans_api_key));
    }
}

void SetStatus(DialogState *state, const std::wstring &message, bool error) {
    if (!state || !state->status) return;
    state->status_error = error;
    SetWindowTextW(state->status, message.c_str());
    InvalidateRect(state->status, nullptr, TRUE);
    if (error) MessageBeep(MB_ICONWARNING);
}

void SetListSubItem(HWND list, int row, int col, const std::wstring &text) {
    LVITEMW item{};
    item.iSubItem = col;
    item.pszText = const_cast<wchar_t *>(text.c_str());
    SendMessageW(list, LVM_SETITEMTEXTW, static_cast<WPARAM>(row),
                 reinterpret_cast<LPARAM>(&item));
}

void RebuildRuleDisplayRows(DialogState *state) {
    if (!state) return;
    state->display_rows.clear();
    for (const auto &rule : state->rules_doc.rules) {
        state->display_rows.push_back({rule.process_name, rule.mode, true});
    }
    for (const auto &builtin : BuiltInAppModeRules()) {
        if (!FindUserAppModeRule(state->rules_doc, builtin.process_name)) {
            state->display_rows.push_back(
                {builtin.process_name, builtin.mode, false});
        }
    }
}

void RefreshRulesList(DialogState *state) {
    if (!state || !state->rules_list) return;
    RebuildRuleDisplayRows(state);
    ListView_DeleteAllItems(state->rules_list);
    for (size_t i = 0; i < state->display_rows.size(); ++i) {
        const auto &row = state->display_rows[i];
        const std::wstring proc = Utf8ToWideString(row.process_name);
        LVITEMW item{};
        item.mask = LVIF_TEXT;
        item.iItem = static_cast<int>(i);
        item.pszText = const_cast<wchar_t *>(proc.c_str());
        SendMessageW(state->rules_list, LVM_INSERTITEMW, 0,
                     reinterpret_cast<LPARAM>(&item));
        SetListSubItem(state->rules_list, static_cast<int>(i), 1,
                       row.mode == AppInputMode::Ascii ? L"英文" : L"中文");
        SetListSubItem(state->rules_list, static_cast<int>(i), 2,
                       row.is_user_rule ? L"自定义" : L"内置默认");
    }
}

bool PickSyncDirectory(HWND owner, const std::wstring &initial_dir,
                       std::wstring *chosen_dir) {
    if (!chosen_dir) return false;
    IFileOpenDialog *dialog = nullptr;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog))) ||
        !dialog) {
        return false;
    }
    DWORD options = 0;
    if (SUCCEEDED(dialog->GetOptions(&options))) {
        dialog->SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM |
                           FOS_PATHMUSTEXIST);
    }
    dialog->SetTitle(L"选择多端数据同步目录");
    if (!initial_dir.empty()) {
        IShellItem *folder = nullptr;
        if (SUCCEEDED(SHCreateItemFromParsingName(initial_dir.c_str(), nullptr,
                                                  IID_PPV_ARGS(&folder))) &&
            folder) {
            dialog->SetFolder(folder);
            folder->Release();
        }
    }
    bool picked = false;
    if (SUCCEEDED(dialog->Show(owner))) {
        IShellItem *result = nullptr;
        if (SUCCEEDED(dialog->GetResult(&result)) && result) {
            PWSTR path = nullptr;
            if (SUCCEEDED(result->GetDisplayName(SIGDN_FILESYSPATH, &path)) &&
                path) {
                *chosen_dir = path;
                CoTaskMemFree(path);
                picked = !chosen_dir->empty();
            }
            result->Release();
        }
    }
    dialog->Release();
    return picked;
}

bool PickFontName(HWND owner, const std::wstring &initial_face,
                  std::wstring *chosen_face) {
    if (!chosen_face) return false;
    LOGFONTW lf{};
    lf.lfHeight = -19;
    lf.lfWeight = FW_NORMAL;
    lf.lfCharSet = DEFAULT_CHARSET;
    if (!initial_face.empty()) {
        wcsncpy_s(lf.lfFaceName, LF_FACESIZE, initial_face.c_str(), _TRUNCATE);
    }
    CHOOSEFONTW dialog{};
    dialog.lStructSize = sizeof(dialog);
    dialog.hwndOwner = owner;
    dialog.lpLogFont = &lf;
    dialog.Flags = CF_SCREENFONTS | CF_INITTOLOGFONTSTRUCT | CF_FORCEFONTEXIST;
    if (!ChooseFontW(&dialog)) return false;
    if (lf.lfFaceName[0] == L'\0') return false;
    *chosen_face = lf.lfFaceName;
    return true;
}

bool ParseIntRange(const std::wstring &text, int min_val, int max_val,
                   int *out) {
    if (!out) return false;
    std::string ascii;
    ascii.reserve(text.size());
    for (wchar_t ch : text) {
        if (ch == L' ' || ch == L'\t') continue;
        if (ch > 0x7F) return false;
        ascii.push_back(static_cast<char>(ch));
    }
    if (ascii.empty()) return false;
    int value = 0;
    const auto res =
        std::from_chars(ascii.data(), ascii.data() + ascii.size(), value);
    if (res.ec != std::errc{} || res.ptr != ascii.data() + ascii.size()) {
        return false;
    }
    if (value < min_val || value > max_val) return false;
    *out = value;
    return true;
}

void UpdatePunctuationCheckboxStates(DialogState *state) {
    if (!state || !state->punct_mode_combo) return;
    const LRESULT sel =
        SendMessageW(state->punct_mode_combo, CB_GETCURSEL, 0, 0);
    const BOOL chinese_punct = (sel != 1) ? TRUE : FALSE;
    for (HWND cb : {state->auto_pair_check, state->punct_bracket_check,
                    state->punct_angle_check, state->punct_backslash_check,
                    state->punct_caret_check, state->punct_underscore_check,
                    state->punct_yuan_check}) {
        if (cb) EnableWindow(cb, chinese_punct);
    }
}

void PopulateControls(DialogState *state) {
    if (!state) return;

    // Tab 0: Input & Punctuation
    int schema_index = 0;
    if (state->schema == "flypyPhonetic") schema_index = 1;
    else if (state->schema == "fullPinyin") schema_index = 2;
    SendMessageW(state->schema_combo, CB_SETCURSEL, schema_index, 0);
    SendMessageW(state->script_combo, CB_SETCURSEL,
                 state->traditional ? 1 : 0, 0);
    SendMessageW(state->width_combo, CB_SETCURSEL,
                 state->full_width ? 1 : 0, 0);
    SendMessageW(state->punct_mode_combo, CB_SETCURSEL,
                 state->ascii_punctuation ? 1 : 0, 0);
    SendMessageW(state->auto_pair_check, BM_SETCHECK,
                 state->auto_pair ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->punct_bracket_check, BM_SETCHECK,
                 state->punctuation.bracket ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->punct_angle_check, BM_SETCHECK,
                 state->punctuation.angle ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->punct_backslash_check, BM_SETCHECK,
                 state->punctuation.backslash ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->punct_caret_check, BM_SETCHECK,
                 state->punctuation.caret ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->punct_underscore_check, BM_SETCHECK,
                 state->punctuation.underscore ? BST_CHECKED : BST_UNCHECKED,
                 0);
    SendMessageW(state->punct_yuan_check, BM_SETCHECK,
                 state->punctuation.yuan ? BST_CHECKED : BST_UNCHECKED, 0);
    UpdatePunctuationCheckboxStates(state);

    // Tab 1: Appearance & Layout
    SendMessageW(state->theme_combo, CB_SETCURSEL,
                 state->light_theme ? 1 : 0, 0);
    SetWindowTextW(state->chinese_font, state->appearance.chinese_font.c_str());
    SetWindowTextW(state->english_font, state->appearance.english_font.c_str());
    SendMessageW(
        state->layout, CB_SETCURSEL,
        state->appearance.layout == CandidateLayoutDirection::Vertical ? 1 : 0,
        0);
    int density_index = 1;
    if (state->appearance.density == CandidateDensity::Compact) {
        density_index = 0;
    } else if (state->appearance.density == CandidateDensity::Relaxed) {
        density_index = 2;
    }
    SendMessageW(state->density, CB_SETCURSEL, density_index, 0);
    SetWindowTextW(state->corner_radius,
                   std::to_wstring(state->appearance.corner_radius).c_str());
    SetWindowTextW(state->panel_padding,
                   std::to_wstring(state->appearance.panel_padding).c_str());

    // Tab 2: App Rules
    SendMessageW(state->remember_app_check, BM_SETCHECK,
                 state->remember_app ? BST_CHECKED : BST_UNCHECKED, 0);

    // Tab 3: Data Sync
    if (state->sync_dir_edit) {
        const std::wstring display = state->sync_dir.empty()
                                         ? DefaultDataDirectory()
                                         : state->sync_dir;
        SetWindowTextW(state->sync_dir_edit, display.c_str());
    }

    // Tab 4: Translation
    if (state->trans_show_gloss) {
        SendMessageW(
            state->trans_show_gloss, BM_SETCHECK,
            state->translation.show_english_gloss ? BST_CHECKED : BST_UNCHECKED,
            0);
    }
    if (state->trans_show_phonetic) {
        SendMessageW(
            state->trans_show_phonetic, BM_SETCHECK,
            state->translation.show_phonetic ? BST_CHECKED : BST_UNCHECKED, 0);
    }
    if (state->trans_ctrl_enter) {
        SendMessageW(state->trans_ctrl_enter, BM_SETCHECK,
                     state->translation.candidate_translation_enabled
                         ? BST_CHECKED
                         : BST_UNCHECKED,
                     0);
    }
    if (state->trans_target_lang) {
        SendMessageW(state->trans_target_lang, CB_SETCURSEL,
                     static_cast<WPARAM>(state->translation.target_language),
                     0);
    }
    if (state->trans_provider) {
        SendMessageW(state->trans_provider, CB_SETCURSEL,
                     static_cast<WPARAM>(state->translation.online_provider),
                     0);
    }
    if (state->trans_api_key) {
        SetWindowTextW(
            state->trans_api_key,
            Utf8ToWideString(state->translation_api_key).c_str());
    }
    UpdateTranslationProviderUi(state);
}

bool SaveAllSettings(DialogState *state) {
    if (!state) return false;

    int radius = kDefaultCornerRadius;
    if (!ParseIntRange(ControlText(state->corner_radius), kMinCornerRadius,
                       kMaxCornerRadius, &radius)) {
        TabCtrl_SetCurSel(state->tab, 1);
        ShowTab(state, 1);
        SetStatus(state, L"圆角大小须为 0～20 的整数。", true);
        SetFocus(state->corner_radius);
        return false;
    }
    int padding = kDefaultPanelPadding;
    if (!ParseIntRange(ControlText(state->panel_padding), kMinPanelPadding,
                       kMaxPanelPadding, &padding)) {
        TabCtrl_SetCurSel(state->tab, 1);
        ShowTab(state, 1);
        SetStatus(state, L"内边距须为 0～16 的整数。", true);
        SetFocus(state->panel_padding);
        return false;
    }

    const LRESULT schema_sel =
        SendMessageW(state->schema_combo, CB_GETCURSEL, 0, 0);
    const std::string schema =
        schema_sel == 1 ? "flypyPhonetic"
                        : (schema_sel == 2 ? "fullPinyin" : "flypyShape");
    const bool traditional =
        SendMessageW(state->script_combo, CB_GETCURSEL, 0, 0) == 1;
    const bool full_width =
        SendMessageW(state->width_combo, CB_GETCURSEL, 0, 0) == 1;
    const bool ascii_punct =
        SendMessageW(state->punct_mode_combo, CB_GETCURSEL, 0, 0) == 1;
    const bool auto_pair =
        SendMessageW(state->auto_pair_check, BM_GETCHECK, 0, 0) == BST_CHECKED;

    PunctuationSettings punct;
    punct.bracket = SendMessageW(state->punct_bracket_check, BM_GETCHECK, 0, 0) ==
                    BST_CHECKED;
    punct.angle = SendMessageW(state->punct_angle_check, BM_GETCHECK, 0, 0) ==
                  BST_CHECKED;
    punct.backslash =
        SendMessageW(state->punct_backslash_check, BM_GETCHECK, 0, 0) ==
        BST_CHECKED;
    punct.caret = SendMessageW(state->punct_caret_check, BM_GETCHECK, 0, 0) ==
                  BST_CHECKED;
    punct.underscore =
        SendMessageW(state->punct_underscore_check, BM_GETCHECK, 0, 0) ==
        BST_CHECKED;
    punct.yuan = SendMessageW(state->punct_yuan_check, BM_GETCHECK, 0, 0) ==
                 BST_CHECKED;

    const bool light_theme =
        SendMessageW(state->theme_combo, CB_GETCURSEL, 0, 0) == 1;
    CandidateAppearance updated;
    updated.chinese_font = ControlText(state->chinese_font);
    updated.english_font = ControlText(state->english_font);
    const LRESULT layout_sel = SendMessageW(state->layout, CB_GETCURSEL, 0, 0);
    updated.layout = layout_sel == 1 ? CandidateLayoutDirection::Vertical
                                     : CandidateLayoutDirection::Horizontal;
    const LRESULT density_sel =
        SendMessageW(state->density, CB_GETCURSEL, 0, 0);
    updated.density = density_sel == 0
                          ? CandidateDensity::Compact
                          : (density_sel == 2 ? CandidateDensity::Relaxed
                                              : CandidateDensity::Standard);
    updated.corner_radius = radius;
    updated.panel_padding = padding;
    updated = NormalizeCandidateAppearance(std::move(updated));

    const bool remember_app =
        SendMessageW(state->remember_app_check, BM_GETCHECK, 0, 0) ==
        BST_CHECKED;

    CaptureTranslationControlsToState(state);
    if (state->trans_provider) {
        const LRESULT prov_sel =
            SendMessageW(state->trans_provider, CB_GETCURSEL, 0, 0);
        if (prov_sel >= 0 && prov_sel <= 2) {
            state->translation.online_provider =
                static_cast<OnlineTranslationProvider>(prov_sel);
        }
    }

    if (state->sync_dir != state->initial_sync_dir) {
        const std::wstring old_dir = state->initial_sync_dir.empty()
                                         ? DefaultDataDirectory()
                                         : state->initial_sync_dir;
        const std::wstring new_dir =
            state->sync_dir.empty() ? DefaultDataDirectory() : state->sync_dir;
        std::wstring migrate_err;
        if (!MigrateSyncData(old_dir, new_dir, &migrate_err)) {
            SetStatus(state,
                      migrate_err.empty() ? L"迁移同步数据失败。" : migrate_err,
                      true);
            return false;
        }
        if (!SetCustomSyncDirectory(state->sync_dir)) {
            SetStatus(state, L"保存同步目录设置失败。", true);
            return false;
        }
        state->initial_sync_dir = state->sync_dir;
    }

    std::string file_error;
    const auto rules_path = AppRulesFilePath();
    if (!rules_path.empty() &&
        !SaveAppModeRulesFile(rules_path, state->rules_doc, &file_error)) {
        SetStatus(state, L"保存 app_rules.tsv 失败，请检查文件权限。", true);
        return false;
    }

    if (!SetConfiguredSchema(schema) || !SetTraditional(traditional) ||
        !SetFullWidth(full_width) || !SetAsciiPunctuation(ascii_punct) ||
        !WritePunctuationSettings(punct) || !SetAutoPairPunctuation(auto_pair) ||
        !SetCandidateLightTheme(light_theme) ||
        !WriteCandidateAppearance(updated) ||
        !SetRememberAppMode(remember_app) ||
        !WriteTranslationSettings(state->translation) ||
        !WriteTranslationApiKey(state->translation_api_key)) {
        SetStatus(state, L"写入注册表或密钥存储失败。", true);
        return false;
    }

    state->schema = schema;
    state->traditional = traditional;
    state->full_width = full_width;
    state->ascii_punctuation = ascii_punct;
    state->auto_pair = auto_pair;
    state->punctuation = punct;
    state->light_theme = light_theme;
    state->appearance = updated;
    state->remember_app = remember_app;
    state->result = AppearanceSettingsResult::Saved;
    return true;
}

void ApplyFontToChildren(HWND parent, HFONT font) {
    EnumChildWindows(
        parent,
        [](HWND child, LPARAM param) -> BOOL {
            SendMessageW(child, WM_SETFONT, static_cast<WPARAM>(param), TRUE);
            return TRUE;
        },
        reinterpret_cast<LPARAM>(font));
}

void CreateDialogControls(HWND window, DialogState *state) {
    const UINT dpi = state->dpi;
    const auto S = [dpi](int px) { return Scale(dpi, px); };
    HINSTANCE instance = GetModuleHandleW(nullptr);

    state->font = CreateFontW(-S(14), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                              DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                              CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                              DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");
    state->heading_font = CreateFontW(
        -S(15), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
        OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
        DEFAULT_PITCH | FF_DONTCARE, L"Microsoft YaHei UI");

    const int left = S(kMargin);
    const int content_w = S(kClientWidth - kMargin * 2);
    const int tab_top = S(kMargin);
    const int tab_h = S(kClientHeight - kMargin - 86);

    state->tab = CreateWindowW(
        WC_TABCONTROLW, L"",
        WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS | WS_TABSTOP,
        left, tab_top, content_w, tab_h, window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kTabControl)),
        instance, nullptr);

    const wchar_t *tab_titles[] = {
        L"输入与标点", L"外观与排版", L"应用规则", L"数据同步", L"翻译"
    };
    for (int i = 0; i < 5; ++i) {
        TCITEMW tie{};
        tie.mask = TCIF_TEXT;
        tie.pszText = const_cast<wchar_t *>(tab_titles[i]);
        SendMessageW(state->tab, TCM_INSERTITEMW, static_cast<WPARAM>(i),
                     reinterpret_cast<LPARAM>(&tie));
    }

    RECT page_rc{left, tab_top, left + content_w, tab_top + tab_h};
    SendMessageW(state->tab, TCM_ADJUSTRECT, FALSE,
                 reinterpret_cast<LPARAM>(&page_rc));
    const int px = page_rc.left + S(16);
    const int py = page_rc.top + S(14);
    const int pw = page_rc.right - page_rc.left - S(32);

    std::vector<HWND> heading_labels;

    // -------------------------------------------------------------------------
    // Tab 0: Input & Punctuation
    // -------------------------------------------------------------------------
    {
        int y = py;
        HWND h_scheme = AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"输入方案与模式", WS_CHILD, px, y, pw,
                          S(22), window, nullptr, instance, nullptr));
        heading_labels.push_back(h_scheme);
        y += S(30);

        const int lbl_w = S(86);
        const int cb_w = S(160);
        const int col2_x = px + lbl_w + cb_w + S(36);

        AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"输入方案：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->schema_combo = AddTabControl(
            state, 0,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y, cb_w,
                S(140), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSchemaCombo)),
                instance, nullptr));
        SendMessageW(state->schema_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"小鹤音形"));
        SendMessageW(state->schema_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"小鹤双拼"));
        SendMessageW(state->schema_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"风语全拼"));

        AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"中文简繁：", WS_CHILD, col2_x, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->script_combo = AddTabControl(
            state, 0,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, col2_x + lbl_w, y,
                cb_w, S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kScriptCombo)),
                instance, nullptr));
        SendMessageW(state->script_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"简体中文"));
        SendMessageW(state->script_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"繁体中文"));

        y += S(38);

        AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"字符宽度：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->width_combo = AddTabControl(
            state, 0,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y, cb_w,
                S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kWidthCombo)),
                instance, nullptr));
        SendMessageW(state->width_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"半角"));
        SendMessageW(state->width_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"全角"));

        AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"标点模式：", WS_CHILD, col2_x, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->punct_mode_combo = AddTabControl(
            state, 0,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, col2_x + lbl_w, y,
                cb_w, S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPunctModeCombo)),
                instance, nullptr));
        SendMessageW(state->punct_mode_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"中文标点"));
        SendMessageW(state->punct_mode_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"英文标点"));

        y += S(46);

        HWND h_punct = AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC", L"标点与符号转换", WS_CHILD, px, y, pw,
                          S(22), window, nullptr, instance, nullptr));
        heading_labels.push_back(h_punct);
        y += S(28);

        state->auto_pair_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON",
                L"成对符号自动补全（“” ‘’ （） 【】 《》，光标回移至括号内）",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, pw, S(24),
                window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kAutoPairCheck)),
                instance, nullptr));
        y += S(34);

        AddTabControl(
            state, 0,
            CreateWindowW(L"STATIC",
                          L"中文标点映射（仅中文标点模式下生效）：", WS_CHILD,
                          px, y, pw, S(22), window, nullptr, instance,
                          nullptr));
        y += S(28);

        const int map_col_w = S(220);
        const int map_col2_x = px + map_col_w + S(24);
        state->punct_bracket_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"[ ] 输出【】",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, map_col_w,
                S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kPunctBracketCheck)),
                instance, nullptr));
        state->punct_angle_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"< > 输出《》",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, map_col2_x, y,
                map_col_w, S(24), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPunctAngleCheck)),
                instance, nullptr));
        y += S(30);

        state->punct_backslash_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"\\ 输出、",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, map_col_w,
                S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kPunctBackslashCheck)),
                instance, nullptr));
        state->punct_caret_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"^ 输出……",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, map_col2_x, y,
                map_col_w, S(24), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPunctCaretCheck)),
                instance, nullptr));
        y += S(30);

        state->punct_underscore_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"_ 输出——",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, map_col_w,
                S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kPunctUnderscoreCheck)),
                instance, nullptr));
        state->punct_yuan_check = AddTabControl(
            state, 0,
            CreateWindowW(
                L"BUTTON", L"$ 输出￥",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, map_col2_x, y,
                map_col_w, S(24), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPunctYuanCheck)),
                instance, nullptr));
    }

    // -------------------------------------------------------------------------
    // Tab 1: Appearance & Layout
    // -------------------------------------------------------------------------
    {
        int y = py;
        HWND h_layout = AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"候选窗主题与排版", WS_CHILD, px, y, pw,
                          S(22), window, nullptr, instance, nullptr));
        heading_labels.push_back(h_layout);
        y += S(30);

        const int lbl_w = S(86);
        const int cb_w = S(128);
        const int col2_x = px + lbl_w + cb_w + S(32);

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"候选主题：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->theme_combo = AddTabControl(
            state, 1,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y, cb_w,
                S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kThemeCombo)),
                instance, nullptr));
        SendMessageW(state->theme_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"深色"));
        SendMessageW(state->theme_combo, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"浅色"));

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"候选排列：", WS_CHILD, col2_x, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->layout = AddTabControl(
            state, 1,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, col2_x + lbl_w, y,
                cb_w, S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kLayoutCombo)),
                instance, nullptr));
        SendMessageW(state->layout, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"横排"));
        SendMessageW(state->layout, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"竖排"));

        y += S(38);

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"布局密度：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->density = AddTabControl(
            state, 1,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y, cb_w,
                S(120), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kDensityCombo)),
                instance, nullptr));
        SendMessageW(state->density, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"紧凑"));
        SendMessageW(state->density, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"标准"));
        SendMessageW(state->density, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"宽松"));

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"圆角(0-20)：", WS_CHILD, col2_x, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->corner_radius = AddTabControl(
            state, 1,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"8",
                WS_CHILD | WS_TABSTOP | ES_NUMBER, col2_x + lbl_w, y, S(64),
                S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kCornerRadiusEdit)),
                instance, nullptr));

        const int pad_x = col2_x + lbl_w + S(82);
        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"边距(0-16)：", WS_CHILD, pad_x, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->panel_padding = AddTabControl(
            state, 1,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"4",
                WS_CHILD | WS_TABSTOP | ES_NUMBER, pad_x + lbl_w, y, S(64),
                S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kPanelPaddingEdit)),
                instance, nullptr));

        y += S(48);

        HWND h_font = AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"候选字体", WS_CHILD, px, y, pw, S(22),
                          window, nullptr, instance, nullptr));
        heading_labels.push_back(h_font);
        y += S(30);

        const int font_combo_w = S(260);
        const int pick_w = S(72);

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"中文字体：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->chinese_font = AddTabControl(
            state, 1,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWN |
                    CBS_AUTOHSCROLL,
                px + lbl_w, y, font_combo_w, S(180), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kChineseFontCombo)),
                instance, nullptr));
        for (const wchar_t *face : {L"Microsoft YaHei UI", L"SimHei", L"SimSun",
                                    L"KaiTi", L"FangSong", L"DengXian",
                                    L"Noto Sans SC"}) {
            SendMessageW(state->chinese_font, CB_ADDSTRING, 0,
                         reinterpret_cast<LPARAM>(face));
        }
        AddTabControl(
            state, 1,
            CreateWindowW(
                L"BUTTON", L"选择...", WS_CHILD | WS_TABSTOP,
                px + lbl_w + font_combo_w + S(8), y, pick_w, S(26), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChineseFontPick)),
                instance, nullptr));

        y += S(38);

        AddTabControl(
            state, 1,
            CreateWindowW(L"STATIC", L"英文字体：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->english_font = AddTabControl(
            state, 1,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWN |
                    CBS_AUTOHSCROLL,
                px + lbl_w, y, font_combo_w, S(180), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kEnglishFontCombo)),
                instance, nullptr));
        for (const wchar_t *face : {L"Segoe UI", L"Consolas", L"Cascadia Mono",
                                    L"Arial", L"Calibri", L"Inter",
                                    L"JetBrains Mono"}) {
            SendMessageW(state->english_font, CB_ADDSTRING, 0,
                         reinterpret_cast<LPARAM>(face));
        }
        AddTabControl(
            state, 1,
            CreateWindowW(
                L"BUTTON", L"选择...", WS_CHILD | WS_TABSTOP,
                px + lbl_w + font_combo_w + S(8), y, pick_w, S(26), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kEnglishFontPick)),
                instance, nullptr));

        y += S(36);
        AddTabControl(
            state, 1,
            CreateWindowW(
                L"STATIC",
                L"提示：候选词、编码注释与序号会按字符类型分别采用中文字体与英文字体渲染。",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
    }

    // -------------------------------------------------------------------------
    // Tab 2: App Rules
    // -------------------------------------------------------------------------
    {
        int y = py;
        state->remember_app_check = AddTabControl(
            state, 2,
            CreateWindowW(
                L"BUTTON",
                L"按应用记忆上次中英状态（切换窗口时恢复该应用上次状态）",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, pw, S(24),
                window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kRememberAppCheck)),
                instance, nullptr));
        y += S(32);

        HWND h_rules = AddTabControl(
            state, 2,
            CreateWindowW(
                L"STATIC",
                L"应用默认模式规则（自定义规则保存在 app_rules.tsv，优先于内置规则）",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
        heading_labels.push_back(h_rules);
        y += S(26);

        const int list_h = S(240);
        state->rules_list = AddTabControl(
            state, 2,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
                WS_CHILD | WS_TABSTOP | LVS_REPORT | LVS_SINGLESEL |
                    LVS_SHOWSELALWAYS,
                px, y, pw, list_h, window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRulesList)),
                instance, nullptr));
        ListView_SetExtendedListViewStyle(
            state->rules_list, LVS_EX_FULLROWSELECT | LVS_EX_GRIDLINES);
        SetWindowTheme(state->rules_list, L"Explorer", nullptr);

        LVCOLUMNW col{};
        col.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_SUBITEM;
        col.iSubItem = 0;
        col.pszText = const_cast<wchar_t *>(L"应用进程名");
        col.cx = S(340);
        SendMessageW(state->rules_list, LVM_INSERTCOLUMNW,
                     static_cast<WPARAM>(col.iSubItem),
                     reinterpret_cast<LPARAM>(&col));
        col.iSubItem = 1;
        col.pszText = const_cast<wchar_t *>(L"默认模式");
        col.cx = S(140);
        SendMessageW(state->rules_list, LVM_INSERTCOLUMNW,
                     static_cast<WPARAM>(col.iSubItem),
                     reinterpret_cast<LPARAM>(&col));
        col.iSubItem = 2;
        col.pszText = const_cast<wchar_t *>(L"来源");
        col.cx = S(150);
        SendMessageW(state->rules_list, LVM_INSERTCOLUMNW,
                     static_cast<WPARAM>(col.iSubItem),
                     reinterpret_cast<LPARAM>(&col));

        y += list_h + S(12);

        AddTabControl(
            state, 2,
            CreateWindowW(L"STATIC", L"进程名：", WS_CHILD, px, y + S(3), S(56),
                          S(22), window, nullptr, instance, nullptr));
        state->rule_process = AddTabControl(
            state, 2,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL, px + S(58), y, S(196),
                S(24), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleProcessEdit)),
                instance, nullptr));
        HWND current_btn = AddTabControl(
            state, 2,
            CreateWindowW(
                L"BUTTON", L"当前应用", WS_CHILD | WS_TABSTOP, px + S(260), y,
                S(74), S(26), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kRuleCurrentAppBtn)),
                instance, nullptr));
        if (state->current_process.empty()) {
            EnableWindow(current_btn, FALSE);
        }

        state->rule_mode = AddTabControl(
            state, 2,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + S(340), y,
                S(80), S(100), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleModeCombo)),
                instance, nullptr));
        SendMessageW(state->rule_mode, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"英文"));
        SendMessageW(state->rule_mode, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(L"中文"));
        SendMessageW(state->rule_mode, CB_SETCURSEL, 0, 0);

        AddTabControl(
            state, 2,
            CreateWindowW(
                L"BUTTON", L"添加/更新", WS_CHILD | WS_TABSTOP, px + S(428), y,
                S(92), S(26), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kRuleAddUpdateBtn)),
                instance, nullptr));
        state->rule_delete = AddTabControl(
            state, 2,
            CreateWindowW(
                L"BUTTON", L"删除自定义", WS_CHILD | WS_TABSTOP, px + S(526),
                y, S(98), S(26), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleDeleteBtn)),
                instance, nullptr));
    }

    // -------------------------------------------------------------------------
    // Tab 3: Data Sync
    // -------------------------------------------------------------------------
    {
        int y = py;
        const std::wstring sync_section_title =
            L"多端数据同步（选择网盘 / Syncthing 目录，本机分片 ID：" +
            Utf8ToWideString(DeviceId()) + L"）";
        HWND h_sync = AddTabControl(
            state, 3,
            CreateWindowW(L"STATIC", sync_section_title.c_str(), WS_CHILD, px,
                          y, pw, S(22), window, nullptr, instance, nullptr));
        heading_labels.push_back(h_sync);
        y += S(30);

        const int sync_btn_w = S(96);
        const int sync_edit_w = pw - sync_btn_w * 2 - S(16);
        state->sync_dir_edit = AddTabControl(
            state, 3,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL | ES_READONLY, px, y,
                sync_edit_w, S(25), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirEdit)),
                instance, nullptr));
        AddTabControl(
            state, 3,
            CreateWindowW(
                L"BUTTON", L"选择目录...", WS_CHILD | WS_TABSTOP,
                px + sync_edit_w + S(8), y, sync_btn_w, S(26), window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirPickBtn)),
                instance, nullptr));
        AddTabControl(
            state, 3,
            CreateWindowW(
                L"BUTTON", L"恢复默认", WS_CHILD | WS_TABSTOP,
                px + sync_edit_w + sync_btn_w + S(16), y, sync_btn_w, S(26),
                window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirResetBtn)),
                instance, nullptr));

        y += S(40);
        HWND h_sync_notes = AddTabControl(
            state, 3,
            CreateWindowW(L"STATIC", L"同步说明", WS_CHILD, px, y, pw, S(22),
                          window, nullptr, instance, nullptr));
        heading_labels.push_back(h_sync_notes);
        y += S(28);

        AddTabControl(
            state, 3,
            CreateWindowW(
                L"STATIC",
                L"• 词频按设备分片存储，并采用 30 天半衰期指数衰减，多端各自写入互不冲突。",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
        y += S(24);
        AddTabControl(
            state, 3,
            CreateWindowW(
                L"STATIC",
                L"• 切换目录时自动迁移并按最新时间合并 custom_words.tsv 与应用规则。",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
        y += S(24);
        AddTabControl(
            state, 3,
            CreateWindowW(
                L"STATIC",
                L"• 若使用 Syncthing，建议在忽略规则中排除 *.lock 与 *.tmp 临时文件。",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
    }

    // -------------------------------------------------------------------------
    // Tab 4: Translation (default OFF)
    // -------------------------------------------------------------------------
    {
        int y = py;
        HWND h_trans_local = AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"离线候选词典与快捷翻译（默认关闭）",
                          WS_CHILD, px, y, pw, S(22), window, nullptr,
                          instance, nullptr));
        heading_labels.push_back(h_trans_local);
        y += S(28);

        state->trans_show_gloss = AddTabControl(
            state, 4,
            CreateWindowW(
                L"BUTTON", L"候选词旁显示英文简明释义",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, S(240), S(24),
                window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransShowGlossCheck)),
                instance, nullptr));
        state->trans_show_phonetic = AddTabControl(
            state, 4,
            CreateWindowW(
                L"BUTTON", L"释义旁显示国际音标 (IPA)",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px + S(256), y,
                S(240), S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransShowPhoneticCheck)),
                instance, nullptr));
        y += S(28);

        state->trans_ctrl_enter = AddTabControl(
            state, 4,
            CreateWindowW(
                L"BUTTON",
                L"打字时按 Ctrl+Enter 触发候选词或短句翻译（优先查询本地词典）",
                WS_CHILD | WS_TABSTOP | BS_AUTOCHECKBOX, px, y, pw, S(24),
                window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransCtrlEnterCheck)),
                instance, nullptr));
        y += S(32);

        const int lbl_w = S(86);
        AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"目标语言：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->trans_target_lang = AddTabControl(
            state, 4,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y,
                S(220), S(200), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransTargetLangCombo)),
                instance, nullptr));
        for (const wchar_t *label : {L"英语 (English)", L"日语 (Japanese)",
                                     L"韩语 (Korean)", L"法语 (French)",
                                     L"德语 (German)", L"西班牙语 (Spanish)",
                                     L"俄语 (Russian)"}) {
            SendMessageW(state->trans_target_lang, CB_ADDSTRING, 0,
                         reinterpret_cast<LPARAM>(label));
        }
        y += S(38);

        HWND h_trans_online = AddTabControl(
            state, 4,
            CreateWindowW(
                L"STATIC",
                L"在线翻译回退（仅当按 Ctrl+Enter 且本地词典无结果或选择非英语时使用）",
                WS_CHILD, px, y, pw, S(22), window, nullptr, instance,
                nullptr));
        heading_labels.push_back(h_trans_online);
        y += S(28);

        AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"在线服务：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->trans_provider = AddTabControl(
            state, 4,
            CreateWindowW(
                L"COMBOBOX", L"",
                WS_CHILD | WS_TABSTOP | CBS_DROPDOWNLIST, px + lbl_w, y,
                S(220), S(140), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransProviderCombo)),
                instance, nullptr));
        for (const wchar_t *label :
             {L"仅离线（不联网）", L"OpenAI 兼容接口", L"DeepL / DeepLX"}) {
            SendMessageW(state->trans_provider, CB_ADDSTRING, 0,
                         reinterpret_cast<LPARAM>(label));
        }
        y += S(32);

        AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"接口地址：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->trans_endpoint = AddTabControl(
            state, 4,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL, px + lbl_w, y,
                pw - lbl_w, S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransEndpointEdit)),
                instance, nullptr));
        y += S(32);

        AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"模型名称：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->trans_model = AddTabControl(
            state, 4,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL, px + lbl_w, y,
                S(220), S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransModelEdit)),
                instance, nullptr));
        y += S(32);

        const int test_btn_w = S(104);
        AddTabControl(
            state, 4,
            CreateWindowW(L"STATIC", L"API 密钥：", WS_CHILD, px, y + S(3),
                          lbl_w, S(22), window, nullptr, instance, nullptr));
        state->trans_api_key = AddTabControl(
            state, 4,
            CreateWindowExW(
                WS_EX_CLIENTEDGE, L"EDIT", L"",
                WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL | ES_PASSWORD,
                px + lbl_w, y, pw - lbl_w - test_btn_w - S(8), S(24), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransApiKeyEdit)),
                instance, nullptr));
        state->trans_test_btn = AddTabControl(
            state, 4,
            CreateWindowW(
                L"BUTTON", L"测试连接", WS_CHILD | WS_TABSTOP,
                px + pw - test_btn_w, y, test_btn_w, S(26), window,
                reinterpret_cast<HMENU>(
                    static_cast<INT_PTR>(kTransTestBtn)),
                instance, nullptr));
        y += S(32);

        AddTabControl(
            state, 4,
            CreateWindowW(
                L"STATIC",
                L"提示：API 密钥使用 Windows DPAPI 加密存于本机，不会随目录同步；终端与密码管理器自动禁用在线翻译。",
                WS_CHILD, px, y, pw, S(34), window, nullptr, instance,
                nullptr));
    }

    // -------------------------------------------------------------------------
    // Shared Footer (Status + Action Buttons)
    // -------------------------------------------------------------------------
    const int status_y = S(kClientHeight - kMargin - 60);
    state->status = CreateWindowW(
        L"STATIC", L"修改后点击“保存并应用”立即生效。",
        WS_CHILD | WS_VISIBLE, left, status_y, content_w, S(22), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kStatusLabel)), instance,
        nullptr);

    const int btn_y = S(kClientHeight - kMargin - 30);
    CreateWindowW(
        L"BUTTON", L"恢复默认设置", WS_CHILD | WS_VISIBLE | WS_TABSTOP, left,
        btn_y, S(124), S(30), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kResetDefaultsBtn)),
        instance, nullptr);
    CreateWindowW(
        L"BUTTON", L"保存并应用",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_DEFPUSHBUTTON,
        left + content_w - S(204), btn_y, S(108), S(30), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSaveBtn)), instance,
        nullptr);
    CreateWindowW(
        L"BUTTON", L"取消", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + content_w - S(88), btn_y, S(88), S(30), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kCancelBtn)), instance,
        nullptr);

    ApplyFontToChildren(window, state->font);
    for (HWND heading : heading_labels) {
        SendMessageW(heading, WM_SETFONT,
                     reinterpret_cast<WPARAM>(state->heading_font), TRUE);
    }
    PopulateControls(state);
    RefreshRulesList(state);
    ShowTab(state, 0);
}

LRESULT CALLBACK DialogWindowProc(HWND window, UINT message, WPARAM wparam,
                                  LPARAM lparam) {
    auto *state = reinterpret_cast<DialogState *>(
        GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto *create = reinterpret_cast<const CREATESTRUCTW *>(lparam);
        state = static_cast<DialogState *>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(state));
        state->window = window;
    }
    if (!state) return DefWindowProcW(window, message, wparam, lparam);

    switch (message) {
    case WM_CREATE:
        CreateDialogControls(window, state);
        return 0;

    case WM_CTLCOLORSTATIC: {
        HDC dc = reinterpret_cast<HDC>(wparam);
        HWND target = reinterpret_cast<HWND>(lparam);
        SetBkMode(dc, TRANSPARENT);
        if (target == state->status && state->status_error) {
            SetTextColor(dc, RGB(0xB3, 0x26, 0x1E));
        } else {
            SetTextColor(dc, GetSysColor(COLOR_WINDOWTEXT));
        }
        return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_WINDOW));
    }

    case WM_NOTIFY: {
        const auto *hdr = reinterpret_cast<const NMHDR *>(lparam);
        if (hdr && hdr->idFrom == kTabControl && hdr->code == TCN_SELCHANGE) {
            const int sel = TabCtrl_GetCurSel(state->tab);
            if (sel >= 0 && sel < 5) {
                ShowTab(state, sel);
            }
            return 0;
        }
        if (hdr && hdr->idFrom == kRulesList && hdr->code == LVN_ITEMCHANGED) {
            const auto *lv = reinterpret_cast<const NMLISTVIEW *>(lparam);
            if ((lv->uNewState & LVIS_SELECTED) && lv->iItem >= 0 &&
                static_cast<size_t>(lv->iItem) < state->display_rows.size()) {
                const auto &row = state->display_rows[lv->iItem];
                SetWindowTextW(state->rule_process,
                               Utf8ToWideString(row.process_name).c_str());
                SendMessageW(state->rule_mode, CB_SETCURSEL,
                             row.mode == AppInputMode::Ascii ? 0 : 1, 0);
            }
        }
        return 0;
    }

    case kMsgTransTestResult: {
        TransTestResultPayload *payload =
            reinterpret_cast<TransTestResultPayload *>(lparam);
        if (payload) {
            if (payload->seq == state->translation_test_seq) {
                if (state->trans_test_btn &&
                    state->translation.online_provider !=
                        OnlineTranslationProvider::None) {
                    EnableWindow(state->trans_test_btn, TRUE);
                }
                if (payload->result.success &&
                    !payload->result.candidates.empty()) {
                    SetStatus(
                        state,
                        L"连接测试成功（“你好”→ " +
                            Utf8ToWideString(
                                payload->result.candidates.front()) +
                            L"）。",
                        false);
                } else {
                    SetStatus(
                        state,
                        payload->result.error_message.empty()
                            ? L"连接测试失败，请检查接口地址与 API 密钥。"
                            : L"连接测试失败：" +
                                  payload->result.error_message,
                        true);
                }
            }
            delete payload;
        }
        return 0;
    }

    case WM_COMMAND: {
        const int id = LOWORD(wparam);
        const int code = HIWORD(wparam);
        if (id == kPunctModeCombo && code == CBN_SELCHANGE) {
            UpdatePunctuationCheckboxStates(state);
            return 0;
        }
        if (id == kTransProviderCombo && code == CBN_SELCHANGE) {
            ++state->translation_test_seq;
            CaptureTranslationControlsToState(state);
            const LRESULT sel =
                SendMessageW(state->trans_provider, CB_GETCURSEL, 0, 0);
            if (sel >= 0 && sel <= 2) {
                state->translation.online_provider =
                    static_cast<OnlineTranslationProvider>(sel);
            }
            UpdateTranslationProviderUi(state);
            return 0;
        }
        if (id == kTransTestBtn) {
            CaptureTranslationControlsToState(state);
            const LRESULT sel =
                SendMessageW(state->trans_provider, CB_GETCURSEL, 0, 0);
            if (sel >= 0 && sel <= 2) {
                state->translation.online_provider =
                    static_cast<OnlineTranslationProvider>(sel);
            }
            if (state->translation.online_provider ==
                OnlineTranslationProvider::None) {
                SetStatus(state, L"请先选择在线翻译服务后再测试连接。", true);
                return 0;
            }
            const uint64_t seq = ++state->translation_test_seq;
            auto *params = new TransTestThreadParams{
                window, state->translation, state->translation_api_key, seq};
            if (state->trans_test_btn) {
                EnableWindow(state->trans_test_btn, FALSE);
            }
            SetStatus(state, L"正在测试在线翻译连接…", false);
            HANDLE worker = CreateThread(nullptr, 0, RunTransTestThread, params,
                                         0, nullptr);
            if (worker) {
                CloseHandle(worker);
            } else {
                delete params;
                if (state->trans_test_btn) {
                    EnableWindow(state->trans_test_btn, TRUE);
                }
                SetStatus(state, L"无法启动连接测试线程。", true);
            }
            return 0;
        }
        if (id == kChineseFontPick) {
            std::wstring chosen;
            if (PickFontName(window, ControlText(state->chinese_font), &chosen)) {
                SetWindowTextW(state->chinese_font, chosen.c_str());
            }
            return 0;
        }
        if (id == kEnglishFontPick) {
            std::wstring chosen;
            if (PickFontName(window, ControlText(state->english_font), &chosen)) {
                SetWindowTextW(state->english_font, chosen.c_str());
            }
            return 0;
        }
        if (id == kRuleCurrentAppBtn && !state->current_process.empty()) {
            SetWindowTextW(state->rule_process,
                           Utf8ToWideString(state->current_process).c_str());
            return 0;
        }
        if (id == kRuleAddUpdateBtn) {
            const std::string proc =
                NormalizeProcessName(WideToUtf8String(ControlText(state->rule_process)));
            if (proc.empty()) {
                SetStatus(state, L"请输入有效的应用进程名（例如 notepad.exe）。", true);
                SetFocus(state->rule_process);
                return 0;
            }
            const LRESULT mode_sel =
                SendMessageW(state->rule_mode, CB_GETCURSEL, 0, 0);
            const AppInputMode mode =
                mode_sel == 1 ? AppInputMode::Chinese : AppInputMode::Ascii;
            SetUserAppModeRule(&state->rules_doc, proc, mode);
            RefreshRulesList(state);
            SetStatus(state,
                      L"已更新规则：" + Utf8ToWideString(proc) + L"（" +
                          (mode == AppInputMode::Ascii ? L"英文" : L"中文") +
                          L"）。点击“保存并应用”完成保存。",
                      false);
            return 0;
        }
        if (id == kRuleDeleteBtn) {
            std::string proc =
                NormalizeProcessName(WideToUtf8String(ControlText(state->rule_process)));
            if (proc.empty()) {
                const int sel = ListView_GetNextItem(state->rules_list, -1,
                                                     LVNI_SELECTED);
                if (sel >= 0 &&
                    static_cast<size_t>(sel) < state->display_rows.size()) {
                    proc = state->display_rows[sel].process_name;
                }
            }
            if (proc.empty()) {
                SetStatus(state, L"请先选择或输入要删除的自定义规则。", true);
                return 0;
            }
            if (RemoveUserAppModeRule(&state->rules_doc, proc)) {
                RefreshRulesList(state);
                SetStatus(state,
                          L"已删除自定义规则：" + Utf8ToWideString(proc) +
                              L"。点击“保存并应用”完成保存。",
                          false);
            } else {
                SetStatus(state, L"该项不是自定义规则（内置规则可被自定义覆盖）。",
                          true);
            }
            return 0;
        }
        if (id == kSyncDirPickBtn) {
            std::wstring chosen;
            const std::wstring initial = state->sync_dir.empty()
                                             ? DefaultDataDirectory()
                                             : state->sync_dir;
            if (PickSyncDirectory(window, initial, &chosen)) {
                state->sync_dir = chosen;
                SetWindowTextW(state->sync_dir_edit, state->sync_dir.c_str());
                SetStatus(state, L"已选择同步目录，点击“保存并应用”完成迁移并生效。",
                          false);
            }
            return 0;
        }
        if (id == kSyncDirResetBtn) {
            state->sync_dir.clear();
            SetWindowTextW(state->sync_dir_edit, DefaultDataDirectory().c_str());
            SetStatus(state, L"已恢复默认本地目录，点击“保存并应用”生效。", false);
            return 0;
        }
        if (id == kResetDefaultsBtn) {
            ++state->translation_test_seq;
            if (state->remember_app_check) {
                state->remember_app =
                    SendMessageW(state->remember_app_check, BM_GETCHECK, 0, 0) ==
                    BST_CHECKED;
            }
            state->schema = "flypyShape";
            state->traditional = false;
            state->full_width = false;
            state->ascii_punctuation = false;
            state->auto_pair = false;
            state->punctuation = PunctuationSettings{};
            state->light_theme = false;
            state->appearance = CandidateAppearance{};
            state->translation = TranslationSettings{};
            state->translation_api_key.clear();
            PopulateControls(state);
            SetStatus(state, L"已重置为默认输入、外观与翻译设置，点击“保存并应用”生效。",
                      false);
            return 0;
        }
        if (id == kSaveBtn || id == IDOK) {
            if (SaveAllSettings(state)) {
                DestroyWindow(window);
            }
            return 0;
        }
        if (id == kCancelBtn || id == IDCANCEL) {
            DestroyWindow(window);
            return 0;
        }
        break;
    }

    case WM_CLOSE:
        DestroyWindow(window);
        return 0;

    case WM_NCDESTROY:
        SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

bool EnsureDialogClass() {
    static ATOM atom = 0;
    if (atom) return true;
    WNDCLASSW wc{};
    wc.lpfnWndProc = DialogWindowProc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(IDC_ARROW));
    wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wc.lpszClassName = kDialogClass;
    atom = RegisterClassW(&wc);
    return atom != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS;
}

class CommonControlsActivation final {
public:
    CommonControlsActivation() {
        HMODULE module = nullptr;
        if (!GetModuleHandleExW(
                GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                    GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                reinterpret_cast<LPCWSTR>(&ShowAppearanceSettingsDialog),
                &module)) {
            return;
        }
        ACTCTXW context{sizeof(context)};
        context.dwFlags =
            ACTCTX_FLAG_HMODULE_VALID | ACTCTX_FLAG_RESOURCE_NAME_VALID;
        context.hModule = module;
        context.lpResourceName = MAKEINTRESOURCEW(kCommonControlsManifest);
        context_ = CreateActCtxW(&context);
        if (context_ != INVALID_HANDLE_VALUE &&
            !ActivateActCtx(context_, &cookie_)) {
            cookie_ = 0;
        }
    }
    ~CommonControlsActivation() {
        if (cookie_) DeactivateActCtx(0, cookie_);
        if (context_ != INVALID_HANDLE_VALUE) ReleaseActCtx(context_);
    }
    CommonControlsActivation(const CommonControlsActivation &) = delete;
    CommonControlsActivation &operator=(const CommonControlsActivation &) = delete;

private:
    HANDLE context_ = INVALID_HANDLE_VALUE;
    ULONG_PTR cookie_ = 0;
};

}  // namespace

AppearanceSettingsResult ShowAppearanceSettingsDialog(
    HWND owner, std::string_view current_process) {
    CommonControlsActivation activation;
    INITCOMMONCONTROLSEX controls{sizeof(controls),
                                 ICC_TAB_CLASSES | ICC_LISTVIEW_CLASSES};
    InitCommonControlsEx(&controls);

    if (!EnsureDialogClass()) {
        MessageBoxW(owner, L"无法创建设置窗口。", L"风语输入法",
                    MB_OK | MB_ICONERROR);
        return AppearanceSettingsResult::Cancelled;
    }

    DialogState state;
    state.current_process = NormalizeProcessName(current_process);
    state.schema = ConfiguredSchema();
    state.traditional = Traditional();
    state.full_width = FullWidth();
    state.ascii_punctuation = AsciiPunctuation();
    state.auto_pair = AutoPairPunctuation();
    state.punctuation = ReadPunctuationSettings();
    state.light_theme = CandidateLightTheme();
    state.appearance = ReadCandidateAppearance();
    state.remember_app = RememberAppMode();
    state.initial_sync_dir = CustomSyncDirectory();
    state.sync_dir = state.initial_sync_dir;
    state.translation = ReadTranslationSettings();
    state.translation_api_key = ReadTranslationApiKey();
    const auto rules_path = AppRulesFilePath();
    if (!rules_path.empty()) {
        LoadAppModeRulesFile(rules_path, &state.rules_doc, nullptr);
    }

    constexpr DWORD style = WS_CAPTION | WS_SYSMENU;
    constexpr DWORD ex_style = WS_EX_DLGMODALFRAME | WS_EX_CONTROLPARENT;
    const UINT dpi =
        owner && IsWindow(owner) ? GetDpiForWindow(owner) : GetDpiForSystem();
    state.dpi = dpi == 0 ? 96 : dpi;

    RECT frame{0, 0, Scale(state.dpi, kClientWidth),
               Scale(state.dpi, kClientHeight)};
    AdjustWindowRectExForDpi(&frame, style, FALSE, ex_style, state.dpi);

    const HWND window = CreateWindowExW(
        ex_style, kDialogClass, L"风语输入法设置", style, CW_USEDEFAULT,
        CW_USEDEFAULT, frame.right - frame.left, frame.bottom - frame.top, owner,
        nullptr, GetModuleHandleW(nullptr), &state);
    if (!window) return AppearanceSettingsResult::Cancelled;

    RECT owner_bounds{};
    RECT window_bounds{};
    GetWindowRect(owner && IsWindow(owner) ? owner : GetDesktopWindow(),
                  &owner_bounds);
    GetWindowRect(window, &window_bounds);
    SetWindowPos(
        window, HWND_TOP,
        owner_bounds.left +
            ((owner_bounds.right - owner_bounds.left) -
             (window_bounds.right - window_bounds.left)) /
                2,
        owner_bounds.top +
            ((owner_bounds.bottom - owner_bounds.top) -
             (window_bounds.bottom - window_bounds.top)) /
                2,
        0, 0, SWP_NOSIZE);

    if (owner && IsWindow(owner)) EnableWindow(owner, FALSE);
    ShowWindow(window, SW_SHOW);
    UpdateWindow(window);

    MSG message{};
    while (IsWindow(window) && GetMessageW(&message, nullptr, 0, 0) > 0) {
        if (message.message == WM_KEYDOWN && message.wParam == VK_ESCAPE) {
            SendMessageW(window, WM_CLOSE, 0, 0);
            continue;
        }
        if (!IsDialogMessageW(window, &message)) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }

    if (owner && IsWindow(owner)) {
        EnableWindow(owner, TRUE);
        SetForegroundWindow(owner);
    }
    return state.result;
}

}  // namespace fengyu
#endif

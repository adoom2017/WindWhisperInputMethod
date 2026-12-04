#include "AppearanceSettingsDialog.h"

#ifdef _WIN32
#include <commctrl.h>
#include <commdlg.h>
#include <shobjidl.h>
#include <uxtheme.h>

#include <algorithm>
#include <charconv>
#include <cwchar>
#include <iterator>
#include <string>
#include <vector>

#include "../CandidateWindow/CandidateLayout.h"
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
constexpr int kClientHeight = 720;
constexpr int kMargin = 20;

constexpr int kChineseFontCombo = 2001;
constexpr int kChineseFontPick = 2002;
constexpr int kEnglishFontCombo = 2003;
constexpr int kEnglishFontPick = 2004;
constexpr int kLayoutCombo = 2005;
constexpr int kDensityCombo = 2006;
constexpr int kCornerRadiusEdit = 2007;
constexpr int kPanelPaddingEdit = 2008;
constexpr int kAutoPairCheck = 2009;
constexpr int kRememberAppCheck = 2010;

constexpr int kRulesList = 2020;
constexpr int kRuleProcessEdit = 2021;
constexpr int kRuleCurrentAppBtn = 2022;
constexpr int kRuleModeCombo = 2023;
constexpr int kRuleAddUpdateBtn = 2024;
constexpr int kRuleDeleteBtn = 2025;

constexpr int kSyncDirEdit = 2026;
constexpr int kSyncDirPickBtn = 2027;
constexpr int kSyncDirResetBtn = 2028;

constexpr int kResetAppearanceBtn = 2030;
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
    CandidateAppearance appearance;
    bool auto_pair = false;
    bool remember_app = true;
    std::wstring initial_sync_dir;
    std::wstring sync_dir;

    HWND window = nullptr;
    HWND chinese_font = nullptr;
    HWND english_font = nullptr;
    HWND layout = nullptr;
    HWND density = nullptr;
    HWND corner_radius = nullptr;
    HWND panel_padding = nullptr;
    HWND auto_pair_check = nullptr;
    HWND remember_app_check = nullptr;
    HWND rules_list = nullptr;
    HWND rule_process = nullptr;
    HWND rule_mode = nullptr;
    HWND rule_delete = nullptr;
    HWND sync_dir_edit = nullptr;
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

std::wstring ControlText(HWND control) {
    if (!control) return {};
    const int length = GetWindowTextLengthW(control);
    std::wstring value(static_cast<size_t>(length) + 1, L'\0');
    if (length > 0) GetWindowTextW(control, value.data(), length + 1);
    value.resize(static_cast<size_t>(length));
    return value;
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
    // Show user rules first, then built-in defaults that are not overridden.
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

void PopulateAppearanceControls(DialogState *state) {
    if (!state) return;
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
    SendMessageW(state->auto_pair_check, BM_SETCHECK,
                 state->auto_pair ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(state->remember_app_check, BM_SETCHECK,
                 state->remember_app ? BST_CHECKED : BST_UNCHECKED, 0);
    if (state->sync_dir_edit) {
        const std::wstring display = state->sync_dir.empty()
                                         ? DefaultDataDirectory()
                                         : state->sync_dir;
        SetWindowTextW(state->sync_dir_edit, display.c_str());
    }
}

bool SaveAllSettings(DialogState *state) {
    if (!state) return false;
    int radius = kDefaultCornerRadius;
    if (!ParseIntRange(ControlText(state->corner_radius), kMinCornerRadius,
                       kMaxCornerRadius, &radius)) {
        SetStatus(state, L"圆角大小须为 0～20 的整数。", true);
        SetFocus(state->corner_radius);
        return false;
    }
    int padding = kDefaultPanelPadding;
    if (!ParseIntRange(ControlText(state->panel_padding), kMinPanelPadding,
                       kMaxPanelPadding, &padding)) {
        SetStatus(state, L"内边距须为 0～16 的整数。", true);
        SetFocus(state->panel_padding);
        return false;
    }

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

    const bool auto_pair =
        SendMessageW(state->auto_pair_check, BM_GETCHECK, 0, 0) == BST_CHECKED;
    const bool remember_app =
        SendMessageW(state->remember_app_check, BM_GETCHECK, 0, 0) ==
        BST_CHECKED;

    std::string file_error;
    const auto rules_path = AppRulesFilePath();
    if (!rules_path.empty() &&
        !SaveAppModeRulesFile(rules_path, state->rules_doc, &file_error)) {
        SetStatus(state, L"保存 app_rules.tsv 失败，请检查文件权限。", true);
        return false;
    }
    if (!WriteCandidateAppearance(updated) ||
        !SetAutoPairPunctuation(auto_pair) || !SetRememberAppMode(remember_app)) {
        SetStatus(state, L"写入注册表设置失败。", true);
        return false;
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
    state->appearance = updated;
    state->auto_pair = auto_pair;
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

    int y = S(kMargin);
    const int left = S(kMargin);
    const int content_w = S(kClientWidth - kMargin * 2);

    HWND h1 = CreateWindowW(L"STATIC", L"候选窗外观与标点设置",
                            WS_CHILD | WS_VISIBLE, left, y, content_w, S(22),
                            window, nullptr, instance, nullptr);
    y += S(28);

    const int label_w = S(86);
    const int combo_w = S(210);
    const int pick_w = S(64);
    const int col2_x = left + label_w + combo_w + pick_w + S(24);

    // Row 1: Chinese font & English font
    CreateWindowW(L"STATIC", L"中文字体：", WS_CHILD | WS_VISIBLE, left,
                  y + S(3), label_w, S(22), window, nullptr, instance, nullptr);
    state->chinese_font = CreateWindowW(
        L"COMBOBOX", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWN |
            CBS_AUTOHSCROLL,
        left + label_w, y, combo_w, S(180), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChineseFontCombo)),
        instance, nullptr);
    for (const wchar_t *face : {L"Microsoft YaHei UI", L"SimHei", L"SimSun",
                                L"KaiTi", L"FangSong", L"DengXian",
                                L"Noto Sans SC"}) {
        SendMessageW(state->chinese_font, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(face));
    }
    CreateWindowW(L"BUTTON", L"选择...", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                  left + label_w + combo_w + S(6), y, pick_w, S(26), window,
                  reinterpret_cast<HMENU>(static_cast<INT_PTR>(kChineseFontPick)),
                  instance, nullptr);

    CreateWindowW(L"STATIC", L"英文字体：", WS_CHILD | WS_VISIBLE, col2_x,
                  y + S(3), label_w, S(22), window, nullptr, instance, nullptr);
    const int en_combo_w =
        (std::max)(S(120), left + content_w - (col2_x + label_w + pick_w + S(6)));
    state->english_font = CreateWindowW(
        L"COMBOBOX", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWN |
            CBS_AUTOHSCROLL,
        col2_x + label_w, y, en_combo_w, S(180), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kEnglishFontCombo)),
        instance, nullptr);
    for (const wchar_t *face : {L"Segoe UI", L"Consolas", L"Cascadia Mono",
                                L"Arial", L"Calibri", L"Inter",
                                L"JetBrains Mono"}) {
        SendMessageW(state->english_font, CB_ADDSTRING, 0,
                     reinterpret_cast<LPARAM>(face));
    }
    CreateWindowW(L"BUTTON", L"选择...", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
                  col2_x + label_w + en_combo_w + S(6), y, pick_w, S(26), window,
                  reinterpret_cast<HMENU>(static_cast<INT_PTR>(kEnglishFontPick)),
                  instance, nullptr);

    y += S(36);

    // Row 2: Layout, Density, Corner radius, Padding
    CreateWindowW(L"STATIC", L"候选排列：", WS_CHILD | WS_VISIBLE, left,
                  y + S(3), label_w, S(22), window, nullptr, instance, nullptr);
    state->layout = CreateWindowW(
        L"COMBOBOX", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST,
        left + label_w, y, S(100), S(120), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kLayoutCombo)), instance,
        nullptr);
    SendMessageW(state->layout, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"横排"));
    SendMessageW(state->layout, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"竖排"));

    const int density_x = left + label_w + S(114);
    CreateWindowW(L"STATIC", L"密度：", WS_CHILD | WS_VISIBLE, density_x,
                  y + S(3), S(48), S(22), window, nullptr, instance, nullptr);
    state->density = CreateWindowW(
        L"COMBOBOX", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST,
        density_x + S(48), y, S(96), S(120), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kDensityCombo)), instance,
        nullptr);
    SendMessageW(state->density, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"紧凑"));
    SendMessageW(state->density, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"标准"));
    SendMessageW(state->density, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"宽松"));

    const int radius_x = density_x + S(158);
    CreateWindowW(L"STATIC", L"圆角(0-20)：", WS_CHILD | WS_VISIBLE, radius_x,
                  y + S(3), S(84), S(22), window, nullptr, instance, nullptr);
    state->corner_radius = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", L"8",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER,
        radius_x + S(84), y, S(52), S(24), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kCornerRadiusEdit)),
        instance, nullptr);

    const int pad_x = radius_x + S(148);
    CreateWindowW(L"STATIC", L"边距(0-16)：", WS_CHILD | WS_VISIBLE, pad_x,
                  y + S(3), S(84), S(22), window, nullptr, instance, nullptr);
    state->panel_padding = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", L"4",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_NUMBER,
        pad_x + S(84), y, S(52), S(24), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPanelPaddingEdit)),
        instance, nullptr);

    y += S(36);

    // Row 3: Checkboxes
    state->auto_pair_check = CreateWindowW(
        L"BUTTON", L"成对符号自动补全（“” ‘’ （） 【】 《》，光标回移至括号内）",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX, left, y,
        content_w, S(24), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kAutoPairCheck)), instance,
        nullptr);
    y += S(28);
    state->remember_app_check = CreateWindowW(
        L"BUTTON", L"按应用记忆上次中英状态（切换窗口时恢复该应用上次状态）",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_AUTOCHECKBOX, left, y,
        content_w, S(24), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRememberAppCheck)),
        instance, nullptr);

    y += S(34);

    // Section 2: App Rules
    HWND h2 = CreateWindowW(
        L"STATIC", L"应用默认模式规则（自定义规则保存在 app_rules.tsv，优先于内置规则）",
        WS_CHILD | WS_VISIBLE, left, y, content_w, S(22), window, nullptr,
        instance, nullptr);
    y += S(26);

    const int list_h = S(240);
    state->rules_list = CreateWindowExW(
        WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | LVS_REPORT | LVS_SINGLESEL |
            LVS_SHOWSELALWAYS,
        left, y, content_w, list_h, window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRulesList)), instance,
        nullptr);
    ListView_SetExtendedListViewStyle(
        state->rules_list, LVS_EX_FULLROWSELECT | LVS_EX_GRIDLINES);
    SetWindowTheme(state->rules_list, L"Explorer", nullptr);

    LVCOLUMNW col{};
    col.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_SUBITEM;
    col.iSubItem = 0;
    col.pszText = const_cast<wchar_t *>(L"应用进程名");
    col.cx = S(360);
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
    col.cx = S(160);
    SendMessageW(state->rules_list, LVM_INSERTCOLUMNW,
                 static_cast<WPARAM>(col.iSubItem),
                 reinterpret_cast<LPARAM>(&col));

    y += list_h + S(12);

    // Rule editing row
    CreateWindowW(L"STATIC", L"进程名：", WS_CHILD | WS_VISIBLE, left,
                  y + S(3), S(60), S(22), window, nullptr, instance, nullptr);
    state->rule_process = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL,
        left + S(62), y, S(210), S(24), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleProcessEdit)),
        instance, nullptr);
    HWND current_btn = CreateWindowW(
        L"BUTTON", L"当前应用", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + S(278), y, S(76), S(26), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleCurrentAppBtn)),
        instance, nullptr);
    if (state->current_process.empty()) {
        EnableWindow(current_btn, FALSE);
    }

    state->rule_mode = CreateWindowW(
        L"COMBOBOX", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | CBS_DROPDOWNLIST,
        left + S(362), y, S(86), S(100), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleModeCombo)), instance,
        nullptr);
    SendMessageW(state->rule_mode, CB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(L"英文"));
    SendMessageW(state->rule_mode, CB_ADDSTRING, 0,
                 reinterpret_cast<LPARAM>(L"中文"));
    SendMessageW(state->rule_mode, CB_SETCURSEL, 0, 0);

    CreateWindowW(
        L"BUTTON", L"添加/更新", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + S(456), y, S(96), S(26), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleAddUpdateBtn)),
        instance, nullptr);
    state->rule_delete = CreateWindowW(
        L"BUTTON", L"删除自定义", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + S(560), y, S(104), S(26), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kRuleDeleteBtn)), instance,
        nullptr);

    y += S(38);

    // Section 3: Multi-device Sync Directory
    const std::wstring sync_section_title =
        L"多端数据同步（选择网盘 / Syncthing 目录，本机分片 ID：" +
        Utf8ToWideString(DeviceId()) + L"）";
    HWND h3 = CreateWindowW(
        L"STATIC", sync_section_title.c_str(),
        WS_CHILD | WS_VISIBLE, left, y, content_w, S(22), window, nullptr,
        instance, nullptr);
    y += S(26);
    const int sync_btn_w = S(96);
    const int sync_edit_w = content_w - sync_btn_w * 2 - S(16);
    state->sync_dir_edit = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", L"",
        WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL | ES_READONLY, left,
        y, sync_edit_w, S(25), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirEdit)), instance,
        nullptr);
    CreateWindowW(
        L"BUTTON", L"选择目录...", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + sync_edit_w + S(8), y, sync_btn_w, S(26), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirPickBtn)),
        instance, nullptr);
    CreateWindowW(
        L"BUTTON", L"恢复默认", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        left + sync_edit_w + sync_btn_w + S(16), y, sync_btn_w, S(26), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSyncDirResetBtn)),
        instance, nullptr);
    y += S(30);
    CreateWindowW(
        L"STATIC",
        L"提示：切换目录时自动迁移并按最新时间合并 custom_words.tsv；Syncthing 请忽略 *.lock 与 *.tmp。",
        WS_CHILD | WS_VISIBLE, left, y, content_w, S(20), window, nullptr,
        instance, nullptr);
    y += S(32);

    // Status label
    state->status = CreateWindowW(
        L"STATIC", L"修改后点击“保存并应用”立即生效。",
        WS_CHILD | WS_VISIBLE, left, y, content_w, S(22), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kStatusLabel)), instance,
        nullptr);

    // Bottom buttons
    const int btn_y = S(kClientHeight - kMargin - 30);
    CreateWindowW(
        L"BUTTON", L"恢复默认外观", WS_CHILD | WS_VISIBLE | WS_TABSTOP, left,
        btn_y, S(120), S(30), window,
        reinterpret_cast<HMENU>(static_cast<INT_PTR>(kResetAppearanceBtn)),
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
    SendMessageW(h1, WM_SETFONT, reinterpret_cast<WPARAM>(state->heading_font),
                 TRUE);
    SendMessageW(h2, WM_SETFONT, reinterpret_cast<WPARAM>(state->heading_font),
                 TRUE);
    SendMessageW(h3, WM_SETFONT, reinterpret_cast<WPARAM>(state->heading_font),
                 TRUE);
    PopulateAppearanceControls(state);
    RefreshRulesList(state);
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

    case WM_COMMAND: {
        const int id = LOWORD(wparam);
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
        if (id == kResetAppearanceBtn) {
            state->appearance = CandidateAppearance{};
            PopulateAppearanceControls(state);
            SetStatus(state, L"已重置为默认外观，点击“保存并应用”生效。", false);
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
    INITCOMMONCONTROLSEX controls{sizeof(controls), ICC_LISTVIEW_CLASSES};
    InitCommonControlsEx(&controls);

    if (!EnsureDialogClass()) {
        MessageBoxW(owner, L"无法创建设置窗口。", L"风语输入法",
                    MB_OK | MB_ICONERROR);
        return AppearanceSettingsResult::Cancelled;
    }

    DialogState state;
    state.current_process = NormalizeProcessName(current_process);
    state.appearance = ReadCandidateAppearance();
    state.auto_pair = AutoPairPunctuation();
    state.remember_app = RememberAppMode();
    state.initial_sync_dir = CustomSyncDirectory();
    state.sync_dir = state.initial_sync_dir;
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
        ex_style, kDialogClass, L"风语输入法 — 外观与应用规则设置", style,
        CW_USEDEFAULT, CW_USEDEFAULT, frame.right - frame.left,
        frame.bottom - frame.top, owner, nullptr, GetModuleHandleW(nullptr),
        &state);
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

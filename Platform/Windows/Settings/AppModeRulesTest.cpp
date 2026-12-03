#include "AppModeRules.h"

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>

#define CHECK(condition)                                             \
    do {                                                             \
        if (!(condition)) {                                          \
            std::fprintf(stderr, "AppModeRulesTest failed at %d\n",  \
                         __LINE__);                                  \
            return __LINE__;                                         \
        }                                                            \
    } while (false)

int main() {
    using namespace fengyu;

    // 1. Process name normalization.
    CHECK(NormalizeProcessName("C:\\Program Files\\VS Code\\Code.exe") ==
          "code.exe");
    CHECK(NormalizeProcessName("  C:\\Apps\\Code - Insiders.EXE  ") ==
          "code - insiders.exe");
    CHECK(NormalizeProcessName("/usr/local/bin/WeChat.EXE") == "wechat.exe");
    CHECK(NormalizeProcessName("   ").empty());
    CHECK(NormalizeProcessName("bad\tname.exe").empty());
    CHECK(NormalizeProcessName("bad\nname.exe").empty());

    // 2. Built-in defaults (13 English + 7 Chinese).
    for (const char *ascii_app :
         {"code.exe", "CODE.EXE", "Code - Insiders.exe", "cursor.exe",
          "WindowsTerminal.exe", "powershell.exe", "pwsh.exe", "cmd.exe",
          "devenv.exe", "idea64.exe", "clion64.exe", "pycharm64.exe",
          "wezterm-gui.exe", "alacritty.exe"}) {
        const auto mode = LookupBuiltInAppMode(ascii_app);
        CHECK(mode.has_value());
        CHECK(*mode == AppInputMode::Ascii);
    }
    for (const char *zh_app : {"wechat.exe", "WeChat.exe", "weixin.exe",
                               "WEIXIN.EXE", "feishu.exe", "lark.exe",
                               "dingtalk.exe", "qq.exe", "tim.exe"}) {
        const auto mode = LookupBuiltInAppMode(zh_app);
        CHECK(mode.has_value());
        CHECK(*mode == AppInputMode::Chinese);
    }
    CHECK(!LookupBuiltInAppMode("notepad.exe").has_value());

    // 3. TSV parsing (UTF-8 BOM, CRLF, comments, overrides, errors).
    AppModeRuleDocument doc;
    std::string err;
    const std::string sample =
        "\xEF\xBB\xBF# custom header\r\n"
        "\r\n"
        "Code.exe\tchinese\r\n"
        "notepad.exe\tascii\r\n"
        "C:\\Tools\\MyApp.EXE\tASCII\r\n";
    CHECK(ParseAppModeRulesTsv(sample, &doc, &err));
    CHECK(err.empty());
    CHECK(doc.comments.size() == 1);
    CHECK(doc.rules.size() == 3);
    CHECK(FindUserAppModeRule(doc, "code.exe") == AppInputMode::Chinese);
    CHECK(FindUserAppModeRule(doc, "NOTEPAD.EXE") == AppInputMode::Ascii);
    CHECK(FindUserAppModeRule(doc, "myapp.exe") == AppInputMode::Ascii);

    // Invalid TSV lines should be rejected.
    AppModeRuleDocument bad_doc;
    CHECK(!ParseAppModeRulesTsv("no_tab_here\n", &bad_doc, &err));
    CHECK(!err.empty());
    CHECK(!ParseAppModeRulesTsv("notepad.exe\tinvalid_mode\n", &bad_doc, &err));
    CHECK(!err.empty());
    CHECK(!ParseAppModeRulesTsv("a\tascii\textra\n", &bad_doc, &err));

    // 4. Resolution priority: remembered (if enabled) > user rule > built-in.
    // Built-in code.exe is Ascii, user overrode to Chinese.
    CHECK(ResolveAppInputMode("code.exe", doc, false, AppInputMode::Ascii) ==
          AppInputMode::Chinese);
    CHECK(ResolveAppInputMode("code.exe", doc, true, AppInputMode::Ascii) ==
          AppInputMode::Ascii);
    CHECK(ResolveAppInputMode("code.exe", doc, true, std::nullopt) ==
          AppInputMode::Chinese);

    // Removing user override reverts code.exe to built-in Ascii.
    CHECK(RemoveUserAppModeRule(&doc, "CODE.EXE"));
    CHECK(!RemoveUserAppModeRule(&doc, "CODE.EXE"));
    CHECK(ResolveAppInputMode("code.exe", doc, false, std::nullopt) ==
          AppInputMode::Ascii);

    // Unknown app with no user rule:
    CHECK(!ResolveAppInputMode("unknown.exe", doc, false, std::nullopt)
               .has_value());
    CHECK(ResolveAppInputMode("unknown.exe", doc, true, AppInputMode::Ascii) ==
          AppInputMode::Ascii);
    CHECK(!ResolveAppInputMode("unknown.exe", doc, false, AppInputMode::Ascii)
               .has_value());

    // 5. File save + reload round-trip.
    const std::filesystem::path temp_path =
        std::filesystem::temp_directory_path() /
        "windwhisper-app-mode-rules-test.tsv";
    CHECK(SetUserAppModeRule(&doc, "C:\\Windows\\notepad.exe",
                             AppInputMode::Chinese, &err));
    CHECK(SaveAppModeRulesFile(temp_path, doc, &err));

    AppModeRuleDocument reloaded;
    CHECK(LoadAppModeRulesFile(temp_path, &reloaded, &err));
    CHECK(FindUserAppModeRule(reloaded, "notepad.exe") ==
          AppInputMode::Chinese);
    CHECK(FindUserAppModeRule(reloaded, "myapp.exe") == AppInputMode::Ascii);

    std::error_code ec;
    std::filesystem::remove(temp_path, ec);

    // Missing file loads cleanly as empty document.
    AppModeRuleDocument missing;
    CHECK(LoadAppModeRulesFile(temp_path, &missing, &err));
    CHECK(missing.rules.empty());

    std::printf("AppModeRulesTest passed\n");
    return 0;
}

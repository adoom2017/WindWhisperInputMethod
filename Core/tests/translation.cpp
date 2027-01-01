#include "fy_engine.h"
#include "translation_glossary.h"
#include "translation_protocol.h"

#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#define CHECK(condition)                                              \
    do {                                                              \
        if (!(condition)) {                                           \
            std::cerr << "CHECK failed at line " << __LINE__ << ": " \
                      << #condition << "\n";                          \
            std::exit(EXIT_FAILURE);                                  \
        }                                                             \
    } while (false)

static std::string ReadFile(const char *path) {
    std::ifstream ifs(path, std::ios::binary);
    CHECK(ifs.good());
    std::ostringstream oss;
    oss << ifs.rdbuf();
    return oss.str();
}

int main() {
    const std::string dict_text = ReadFile(FY_DICTIONARY_PATH);
    const std::string glossary_text = ReadFile(FY_GLOSSARY_PATH);

    fy_engine *engine = fy_engine_create(dict_text.data(), dict_text.size());
    CHECK(engine != nullptr);
    CHECK(fy_engine_load_translation_glossary(engine, glossary_text.data(), glossary_text.size()) == 1);

    // 1. Offline lookup checks (including Traditional -> Simplified normalization)
    const char *tr_ptrs[5] = {};
    size_t tr_lens[5] = {};
    const char *ph_ptrs[5] = {};
    size_t ph_lens[5] = {};

    const std::string yusuan = "\xE9\xA2\x84\xE7\xAE\x97";        // 预算
    const std::string yusuan_trad = "\xE9\xA0\x90\xE7\xAE\x97";   // 預算
    size_t n = fy_engine_lookup_translations(
        engine, yusuan.data(), yusuan.size(), tr_ptrs, tr_lens, ph_ptrs, ph_lens, 5);
    CHECK(n >= 1);
    CHECK(std::string(tr_ptrs[0], tr_lens[0]) == "budget");

    size_t nt = fy_engine_lookup_translations(
        engine, yusuan_trad.data(), yusuan_trad.size(), tr_ptrs, tr_lens, ph_ptrs, ph_lens, 5);
    CHECK(nt == n);
    CHECK(std::string(tr_ptrs[0], tr_lens[0]) == "budget");

    // 2. Engine option checks (default OFF, then ON with/without phonetic)
    fy_session *session = fy_session_create(engine);
    CHECK(session != nullptr);
    CHECK(fy_session_select_schema(session, "fullPinyin", 10) == 1);
    for (char ch : std::string("yusuan")) {
        CHECK(fy_session_process_key(session, static_cast<uint32_t>(ch), 0) == 1);
    }

    fy_snapshot snap{};
    CHECK(fy_session_snapshot(session, &snap) == 1);
    CHECK(snap.candidate_count > 0);
    CHECK(snap.candidates[0].comment_len == 0);  // OFF by default

    CHECK(fy_session_set_option(session, "show_english_gloss", 18, 1) == 1);
    CHECK(fy_session_snapshot(session, &snap) == 1);
    CHECK(std::string(snap.candidates[0].text, snap.candidates[0].text_len) == yusuan);
    CHECK(std::string(snap.candidates[0].comment, snap.candidates[0].comment_len) == "budget");

    CHECK(fy_session_set_option(session, "show_phonetic", 13, 1) == 1);
    CHECK(fy_session_snapshot(session, &snap) == 1);
    const std::string with_ipa(snap.candidates[0].comment, snap.candidates[0].comment_len);
    CHECK(with_ipa.find("budget /") == 0);

    // Multi-candidate snapshot pointer integrity (verifies comment buffer never dangles).
    for (size_t i = 0; i < snap.candidate_count; ++i) {
        if (snap.candidates[i].comment_len > 0) {
            CHECK(snap.candidates[i].comment != nullptr);
            const volatile char first_byte = snap.candidates[i].comment[0];
            (void)first_byte;
        }
    }

    // Reverse lookup & calculator modes keep their own comments.
    CHECK(fy_session_select_schema(session, "flypyShape", 10) == 1);
    for (char ch : std::string("ni~")) {
        CHECK(fy_session_process_key(session, static_cast<uint32_t>(ch), 0) == 1);
    }
    CHECK(fy_session_snapshot(session, &snap) == 1);
    CHECK(snap.candidate_count > 0);
    CHECK(std::string(snap.candidates[0].comment, snap.candidates[0].comment_len).find("ni") != std::string::npos);

    fy_session_destroy(session);
    fy_engine_destroy(engine);

    // 3. Online protocol & restricted process checks (shared with Windows)
    {
        auto disabled = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::None, "https://api.openai.com", "k", "gpt-4o-mini", "预算", "en");
        CHECK(!disabled.valid);

        auto missing_key = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::OpenAI, "https://api.openai.com/v1", "", "gpt-4o-mini", "预算", "en");
        CHECK(!missing_key.valid);

        auto ollama = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::OpenAI, "http://127.0.0.1:11434/v1", "", "qwen2.5", "预算", "en");
        CHECK(ollama.valid);
        CHECK(ollama.url_string == "http://127.0.0.1:11434/v1/chat/completions");

        auto ipv6_local = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::OpenAI, "http://[::1]:11434/v1", "", "qwen2.5", "预算", "en");
        CHECK(ipv6_local.valid);
        CHECK(ipv6_local.url.host == "::1");
        CHECK(ipv6_local.url_string == "http://[::1]:11434/v1/chat/completions");

        auto azure_query = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::OpenAI,
            "https://example.openai.azure.com/openai/deployments/gpt4?api-version=2024-06-01#frag",
            "secret", "gpt-4o", "预算", "en");
        CHECK(azure_query.valid);
        CHECK(azure_query.url_string ==
               "https://example.openai.azure.com/openai/deployments/gpt4/chat/completions?api-version=2024-06-01");

        auto bad_port = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::OpenAI, "http://127.0.0.1:8080abc/v1", "", "qwen2.5", "预算", "en");
        CHECK(!bad_port.valid);

        auto deepl_free = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::DeepL, "https://api.deepl.com", "secret:fx", "", "预算", "en");
        CHECK(deepl_free.valid);
        CHECK(deepl_free.url.host == "api-free.deepl.com");
        CHECK(deepl_free.url_string == "https://api-free.deepl.com/v2/translate");
        CHECK(deepl_free.body_json.find("\"target_lang\":\"EN-US\"") != std::string::npos);

        auto deeplx = windwhisper::BuildTranslationRequest(
            windwhisper::TranslationProvider::DeepL, "http://127.0.0.1:1188/translate", "tok", "", "预算", "ja");
        CHECK(deeplx.valid);
        CHECK(deeplx.url.host == "127.0.0.1");
        CHECK(deeplx.url.port == 1188);
        CHECK(deeplx.body_json.find("\"target_lang\":\"JA\"") != std::string::npos);

        auto parsed_openai = windwhisper::ParseTranslationResponse(
            windwhisper::TranslationProvider::OpenAI,
            "https://api.openai.com/v1/chat/completions",
            R"({"choices":[{"message":{"content":"1. budget\n2. estimate"}}]})");
        CHECK(parsed_openai.size() == 2);
        CHECK(parsed_openai[0] == "budget");
        CHECK(parsed_openai[1] == "estimate");

        auto parsed_deepl = windwhisper::ParseTranslationResponse(
            windwhisper::TranslationProvider::DeepL,
            "https://api-free.deepl.com/v2/translate",
            R"({"translations":[{"detected_source_language":"ZH","text":"budget"}]})");
        CHECK(parsed_deepl.size() == 1 && parsed_deepl[0] == "budget");

        auto parsed_deeplx = windwhisper::ParseTranslationResponse(
            windwhisper::TranslationProvider::DeepL,
            "http://127.0.0.1:1188/translate",
            R"({"code":200,"data":"budget","alternatives":["estimate","financial plan"]})");
        CHECK(parsed_deeplx.size() == 3);
        CHECK(parsed_deeplx[0] == "budget");
        CHECK(parsed_deeplx[2] == "financial plan");

        CHECK(windwhisper::IsRestrictedWindowsProcess("WindowsTerminal.exe"));
        CHECK(windwhisper::IsRestrictedWindowsProcess("C:\\Program Files\\1Password\\1Password.exe"));
        CHECK(!windwhisper::IsRestrictedWindowsProcess("notepad.exe"));
    }

    std::cout << "translation core tests passed\n";
    return 0;
}

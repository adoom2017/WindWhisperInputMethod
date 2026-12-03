#include "fy_engine.h"

#include <cstring>
#include <iostream>
#include <string>

#define CHECK(condition)                                              \
    do {                                                              \
        if (!(condition)) {                                           \
            std::cerr << "CHECK failed at line " << __LINE__ << ": " \
                      << #condition << "\n";                          \
            return __LINE__;                                          \
        }                                                             \
    } while (false)

namespace {
constexpr uint32_t kKeyShiftLeft = 0xFFE1;
constexpr uint32_t kKeyShiftRight = 0xFFE2;

bool type_all(fy_session *session, const char *text) {
    for (; *text; ++text) {
        if (!fy_session_process_key(session, static_cast<unsigned char>(*text), 0)) {
            return false;
        }
    }
    return true;
}

bool equals(const char *text, size_t length, const char *expected) {
    return length == std::strlen(expected) &&
           std::memcmp(text, expected, length) == 0;
}

bool expect_commit(fy_session *session, uint32_t key, const char *expected,
                   size_t expected_cursor_back = 0, uint32_t modifiers = 0) {
    if (!fy_session_process_key(session, key, modifiers)) return false;
    fy_snapshot snap{};
    if (!fy_session_snapshot(session, &snap)) return false;
    if (!equals(snap.commit, snap.commit_len, expected)) return false;
    if (snap.commit_cursor_back != expected_cursor_back) return false;
    // Commit and commit_cursor_back must be one-shot per snapshot.
    fy_snapshot second{};
    if (!fy_session_snapshot(session, &second)) return false;
    return second.commit_len == 0 && second.commit_cursor_back == 0;
}
}  // namespace

int main() {
    const char *dict =
        "你好\tnihao\t1000000\tpinyin\t0\n"
        "你\tni\t2000000\tpinyin\t1\n"
        "你\tni\t2000000\tflypy\t2\n";
    fy_engine *engine = fy_engine_create(dict, std::strlen(dict));
    CHECK(engine != nullptr);
    fy_session *session = fy_session_create(engine);
    CHECK(session != nullptr);

    // -------------------------------------------------------------------------
    // 1. Smart half-width punctuation after digits (3.14, 12:30, etc.)
    // -------------------------------------------------------------------------
    // Outside digit context: Chinese punctuation.
    CHECK(expect_commit(session, '.', "。", 0));
    CHECK(expect_commit(session, ':', "：", 0));

    // Direct digit typing: 3.14
    CHECK(!fy_session_process_key(session, '3', 0));
    CHECK(expect_commit(session, '.', ".", 0));
    CHECK(!fy_session_process_key(session, '1', 0));
    CHECK(!fy_session_process_key(session, '4', 0));
    // Another '.' after '4' is still half-width, then consecutive '.' is Chinese.
    CHECK(expect_commit(session, '.', ".", 0));
    CHECK(expect_commit(session, '.', "。", 0));

    // Direct digit typing: 12:30 (including Shift key event before ':')
    CHECK(!fy_session_process_key(session, '1', 0));
    CHECK(!fy_session_process_key(session, '2', 0));
    CHECK(!fy_session_process_key(session, kKeyShiftLeft, 0));
    CHECK(expect_commit(session, ':', ":", 0, 1u));
    CHECK(!fy_session_process_key(session, kKeyShiftRight, 0));
    CHECK(!fy_session_process_key(session, '3', 0));
    CHECK(!fy_session_process_key(session, '0', 0));
    CHECK(expect_commit(session, ':', ":", 0));
    CHECK(expect_commit(session, ':', "：", 0));

    // Verify all digits 0-9 trigger half-width '.' and ':'.
    for (uint32_t d = '0'; d <= '9'; ++d) {
        CHECK(!fy_session_process_key(session, d, 0));
        CHECK(expect_commit(session, '.', ".", 0));
        CHECK(!fy_session_process_key(session, d, 0));
        CHECK(expect_commit(session, ':', ":", 0));
    }

    // Host-text notification via fy_session_note_host_text.
    fy_session_note_host_text(session, "3", 1);
    CHECK(expect_commit(session, '.', ".", 0));
    CHECK(expect_commit(session, '.', "。", 0));

    fy_session_note_host_text(session, "12", 2);
    CHECK(expect_commit(session, ':', ":", 0));
    CHECK(expect_commit(session, ':', "：", 0));

    fy_session_note_host_text(session, "v0", 2);
    CHECK(expect_commit(session, '.', ".", 0));

    // Non-ASCII or empty host text clears digit context.
    fy_session_note_host_text(session, "9", 1);
    fy_session_note_host_text(session, "你好", std::strlen("你好"));
    CHECK(expect_commit(session, '.', "。", 0));

    fy_session_note_host_text(session, "9", 1);
    fy_session_note_host_text(session, "", 0);
    CHECK(expect_commit(session, ':', "：", 0));

    fy_session_note_host_text(session, "9", 1);
    fy_session_note_host_text(session, nullptr, 0);
    CHECK(expect_commit(session, '.', "。", 0));

    // Selecting a candidate with a digit ('1') must NOT trigger digit context.
    CHECK(type_all(session, "ni"));
    CHECK(expect_commit(session, '1', "你", 0));
    CHECK(expect_commit(session, '.', "。", 0));

    // Even if host text was a digit before composing, committing composition + '.'
    // produces Chinese period after the Chinese candidate.
    fy_session_note_host_text(session, "5", 1);
    CHECK(type_all(session, "nihao"));
    CHECK(expect_commit(session, '.', "你好。", 0));

    // Full-shape mode disables smart half-width punctuation after digits.
    CHECK(fy_session_set_option(session, "full_shape", 10, 1));
    fy_session_note_host_text(session, "3", 1);
    CHECK(expect_commit(session, '.', "。", 0));
    fy_session_note_host_text(session, "2", 1);
    CHECK(expect_commit(session, ':', "：", 0));
    CHECK(fy_session_set_option(session, "full_shape", 10, 0));

    // ascii_punct ON passes '.' and ':' through unchanged.
    CHECK(fy_session_set_option(session, "ascii_punct", 11, 1));
    fy_session_note_host_text(session, "3", 1);
    CHECK(!fy_session_process_key(session, '.', 0));
    CHECK(!fy_session_process_key(session, ':', 0));
    CHECK(fy_session_set_option(session, "ascii_punct", 11, 0));

    // Subsequent Chinese composition after 3.14 / 12:30 works cleanly.
    CHECK(!fy_session_process_key(session, '3', 0));
    CHECK(expect_commit(session, '.', ".", 0));
    CHECK(!fy_session_process_key(session, '1', 0));
    CHECK(!fy_session_process_key(session, '4', 0));
    CHECK(type_all(session, "nihao"));
    CHECK(expect_commit(session, ' ', "你好", 0));

    // -------------------------------------------------------------------------
    // 2. Auto-closing paired symbols (auto_pair_punct)
    // -------------------------------------------------------------------------
    // Default is OFF: alternating quotes and single opening brackets, cursor_back == 0.
    CHECK(expect_commit(session, '"', "“", 0));
    CHECK(expect_commit(session, '"', "”", 0));
    CHECK(expect_commit(session, '\'', "‘", 0));
    CHECK(expect_commit(session, '\'', "’", 0));
    CHECK(expect_commit(session, '(', "（", 0));
    CHECK(expect_commit(session, '[', "【", 0));
    CHECK(expect_commit(session, '<', "《", 0));

    // Leave open quote state while OFF, then enable auto_pair_punct:
    CHECK(expect_commit(session, '"', "“", 0));
    CHECK(expect_commit(session, '\'', "‘", 0));

    // Enable auto_pair_punct.
    CHECK(fy_session_set_option(session, "auto_pair_punct", 15, 1));
    CHECK(expect_commit(session, '"', "“”", 1));
    CHECK(expect_commit(session, '"', "“”", 1));
    CHECK(expect_commit(session, '\'', "‘’", 1));
    CHECK(expect_commit(session, '\'', "‘’", 1));
    CHECK(expect_commit(session, '(', "（）", 1));
    CHECK(expect_commit(session, '[', "【】", 1));
    CHECK(expect_commit(session, '<', "《》", 1));

    // Closing brackets and other punctuation still have cursor_back == 0.
    CHECK(expect_commit(session, ')', "）", 0));
    CHECK(expect_commit(session, ']', "】", 0));
    CHECK(expect_commit(session, '>', "》", 0));
    CHECK(expect_commit(session, ',', "，", 0));
    CHECK(expect_commit(session, '.', "。", 0));

    // Respect punct_bracket == 0 and punct_angle == 0 when auto_pair_punct is ON.
    CHECK(fy_session_set_option(session, "punct_bracket", 13, 0));
    CHECK(fy_session_set_option(session, "punct_angle", 11, 0));
    CHECK(!fy_session_process_key(session, '[', 0));
    CHECK(!fy_session_process_key(session, '<', 0));
    // With full_shape ON and punct_bracket/punct_angle OFF, produce full-width single char.
    CHECK(fy_session_set_option(session, "full_shape", 10, 1));
    CHECK(expect_commit(session, '[', "［", 0));
    CHECK(expect_commit(session, '<', "＜", 0));
    CHECK(fy_session_set_option(session, "full_shape", 10, 0));
    CHECK(fy_session_set_option(session, "punct_bracket", 13, 1));
    CHECK(fy_session_set_option(session, "punct_angle", 11, 1));

    // Composing + paired punctuation commits candidate + pair with cursor_back == 1.
    CHECK(type_all(session, "nihao"));
    CHECK(expect_commit(session, '(', "你好（）", 1));
    CHECK(type_all(session, "nihao"));
    CHECK(expect_commit(session, '"', "你好“”", 1));

    // In fullPinyin while composing, '\'' remains syllable separator (not paired).
    CHECK(type_all(session, "ni"));
    CHECK(fy_session_process_key(session, '\'', 0));
    {
        fy_snapshot snap{};
        CHECK(fy_session_snapshot(session, &snap));
        CHECK(snap.commit_len == 0 && snap.commit_cursor_back == 0);
        CHECK(equals(snap.composition, snap.composition_len, "ni'"));
    }
    fy_session_reset(session);

    // In flypyShape while composing, '\'' commits candidate + paired single quotes.
    CHECK(fy_session_select_schema(session, "flypyShape", 10));
    CHECK(type_all(session, "ni"));
    CHECK(expect_commit(session, '\'', "你‘’", 1));
    CHECK(fy_session_select_schema(session, "fullPinyin", 10));

    // ascii_punct ON disables auto-pairing.
    CHECK(fy_session_set_option(session, "ascii_punct", 11, 1));
    for (uint32_t k : {'"', '\'', '(', '[', '<'}) {
        CHECK(!fy_session_process_key(session, k, 0));
        fy_snapshot snap{};
        CHECK(fy_session_snapshot(session, &snap));
        CHECK(snap.commit_len == 0 && snap.commit_cursor_back == 0);
    }
    CHECK(fy_session_set_option(session, "ascii_punct", 11, 0));

    // ascii_mode ON passes keys through and reports ascii_mode == 1.
    CHECK(fy_session_set_option(session, "ascii_mode", 10, 1));
    for (uint32_t k : {'"', '\'', '(', '[', '<', '.', ':'}) {
        CHECK(!fy_session_process_key(session, k, 0));
        fy_snapshot snap{};
        CHECK(fy_session_snapshot(session, &snap));
        CHECK(snap.ascii_mode == 1 && snap.commit_len == 0 && snap.commit_cursor_back == 0);
    }
    CHECK(fy_session_set_option(session, "ascii_mode", 10, 0));

    // Turning auto_pair_punct back OFF restores clean alternating quotes (no dangling open state).
    CHECK(fy_session_set_option(session, "auto_pair_punct", 15, 0));
    CHECK(expect_commit(session, '"', "“", 0));
    CHECK(expect_commit(session, '"', "”", 0));
    CHECK(expect_commit(session, '\'', "‘", 0));
    CHECK(expect_commit(session, '\'', "’", 0));
    CHECK(expect_commit(session, '(', "（", 0));
    CHECK(expect_commit(session, '[', "【", 0));
    CHECK(expect_commit(session, '<', "《", 0));

    // fy_session_reset clears pending commit_cursor_back.
    CHECK(fy_session_set_option(session, "auto_pair_punct", 15, 1));
    CHECK(fy_session_process_key(session, '(', 0));
    fy_session_reset(session);
    {
        fy_snapshot snap{};
        CHECK(fy_session_snapshot(session, &snap));
        CHECK(snap.commit_len == 0 && snap.commit_cursor_back == 0);
    }

    fy_session_destroy(session);
    fy_engine_destroy(engine);
    std::cout << "punctuation tests passed\n";
    return 0;
}

#include "fy_engine.h"
#include "../src/dynamic_commands.h"
#include <cassert>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>

#define CHECK(cond) do { if (!(cond)) throw std::runtime_error("Check failed at line " + std::to_string(__LINE__)); } while (false)

static void type_keys(fy_session *session, const std::string &seq) {
    for (unsigned char ch : seq) {
        CHECK(fy_session_process_key(session, ch, 0));
    }
}

static fy_snapshot snap(fy_session *session) {
    fy_snapshot out{};
    CHECK(fy_session_snapshot(session, &out));
    return out;
}

static std::string cand(const fy_snapshot &s, size_t idx) {
    CHECK(idx < s.candidate_count);
    return {s.candidates[idx].text, s.candidates[idx].text_len};
}

int main() {
    const std::string dict =
        "但\tdan\t1000\tpinyin\t0\n"
        "单\tdan\t900\tpinyin\t1\n"
        "你\tni\t1000\tpinyin\t2\n"
        "再\tzai\t1000\tpinyin\t3\n";
    auto *engine = fy_engine_create(dict.data(), dict.size());
    CHECK(engine != nullptr);

    const auto temp_dir = std::filesystem::temp_directory_path() /
        ("fy-dyn-test-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    CHECK(fy_engine_set_user_data_path(engine, temp_dir.u8string().c_str(), temp_dir.u8string().size()));

    auto *session = fy_session_create(engine);
    CHECK(fy_session_select_schema(session, "fullPinyin", 10));

    // 1. Calculator: =1024*16 -> 16384, equation, grouped, RMB uppercase, hex.
    type_keys(session, "=1024*16");
    auto s = snap(session);
    CHECK(s.is_composing);
    CHECK(s.candidate_count >= 5);
    CHECK(cand(s, 0) == "16384");
    CHECK(cand(s, 1) == "1024*16=16384");
    CHECK(cand(s, 2) == "16,384");
    CHECK(cand(s, 3) == "壹万陆仟叁佰捌拾肆元整");
    CHECK(cand(s, 4) == "0x4000");

    // Space commits candidate #1.
    CHECK(fy_session_process_key(session, 0x20, 0));
    s = snap(session);
    CHECK(std::string(s.commit, s.commit_len) == "16384");
    CHECK(!s.is_composing);

    // 2. Calculator functions, percentage, implicit multiply, and hex input.
    type_keys(session, "=200*15%+sqrt(16)");
    s = snap(session);
    CHECK(cand(s, 0) == "34");
    CHECK(fy_session_process_key(session, 0x1B, 0)); // Escape clears.

    type_keys(session, "=0xff+1");
    s = snap(session);
    CHECK(cand(s, 0) == "256");
    CHECK(fy_session_process_key(session, '=', 0)); // '=' commits result when expr non-empty.
    s = snap(session);
    CHECK(std::string(s.commit, s.commit_len) == "256");

    // 3. Double '=' commits "==".
    type_keys(session, "==");
    s = snap(session);
    CHECK(std::string(s.commit, s.commit_len) == "==");

    // 4. Prefix commands: ;date, ;ts, ;uuid, ;arrow, ;help.
    type_keys(session, ";date");
    s = snap(session);
    CHECK(s.candidate_count >= 4);
    CHECK(cand(s, 0).size() == 10 && cand(s, 0)[4] == '-' && cand(s, 0)[7] == '-');
    CHECK(fy_session_process_key(session, '1', 0));
    s = snap(session);
    CHECK(s.commit_len == 10 && !s.is_composing);

    type_keys(session, ";ts");
    s = snap(session);
    CHECK(s.candidate_count >= 2);
    CHECK(cand(s, 0).size() >= 10);
    CHECK(fy_session_process_key(session, 0x0D, 0));
    s = snap(session);
    CHECK(s.commit_len >= 10 && !s.is_composing);

    type_keys(session, ";week");
    s = snap(session);
    CHECK(s.candidate_count >= 4);
    CHECK(cand(s, 3).size() == 8 && cand(s, 3)[4] == '-' && cand(s, 3)[5] == 'W');
    CHECK(fy_session_process_key(session, 0x1B, 0));

    type_keys(session, ";uuid");
    s = snap(session);
    CHECK(s.candidate_count >= 3);
    const std::string uuid_val = cand(s, 0);
    CHECK(uuid_val.size() == 36 && uuid_val[8] == '-' && uuid_val[14] == '4');
    // Re-snapshotting must keep the same cached UUID until committed/changed.
    auto s2 = snap(session);
    CHECK(cand(s2, 0) == uuid_val);
    CHECK(fy_session_process_key(session, 0x20, 0));
    s = snap(session);
    CHECK(std::string(s.commit, s.commit_len) == uuid_val);

    // 5. Smart Chinese prose fallback: ;dan -> commits "；" and composes "dan" -> "但".
    type_keys(session, ";dan");
    s = snap(session);
    CHECK(std::string(s.commit, s.commit_len) == "；");
    CHECK(s.is_composing);
    CHECK(std::string(s.composition, s.composition_len) == "dan");
    CHECK(s.candidate_count > 0 && cand(s, 0) == "但");
    CHECK(fy_session_process_key(session, 0x1B, 0));

    // 6. Dynamic commands must not pollute user_frequency.
    CHECK(!std::filesystem::exists(temp_dir / "user_frequency.local.tsv"));

    fy_session_destroy(session);
    fy_engine_destroy(engine);
    std::filesystem::remove_all(temp_dir);
    std::cout << "C++ dynamic commands tests passed\n";
    return 0;
}

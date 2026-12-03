#include "fy_engine.h"
#include "../src/user_frequency.h"
#include <chrono>
#include <cmath>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#define CHECK(value) do { if (!(value)) throw std::runtime_error("line " + std::to_string(__LINE__)); } while (false)

static void type(fy_session *session, const std::string &code) {
    for (auto c : code) CHECK(fy_session_process_key(session, static_cast<unsigned char>(c), 0));
}
static std::string first(fy_engine *engine, const char *schema, const char *code = "d", bool traditional = false) {
    auto *session = fy_session_create(engine);
    CHECK(fy_session_select_schema(session, schema, std::strlen(schema)));
    CHECK(fy_session_set_option(session, "traditional", 11, traditional));
    type(session, code);
    fy_snapshot snapshot{};
    CHECK(fy_session_snapshot(session, &snapshot));
    const auto result = snapshot.candidate_count == 0 ? std::string() :
        std::string(snapshot.candidates[0].text, snapshot.candidates[0].text_len);
    fy_session_destroy(session);
    return result;
}
static void choose(fy_engine *engine, const char *schema, const std::string &text, bool traditional = false) {
    auto *session = fy_session_create(engine);
    CHECK(fy_session_select_schema(session, schema, std::strlen(schema)));
    CHECK(fy_session_set_option(session, "traditional", 11, traditional));
    type(session, "d");
    for (;;) {
        fy_snapshot snapshot{};
        CHECK(fy_session_snapshot(session, &snapshot));
        for (size_t i = 0; i < snapshot.candidate_count; ++i) {
            if (std::string(snapshot.candidates[i].text, snapshot.candidates[i].text_len) != text) continue;
            CHECK(fy_session_select_candidate(session, i));
            CHECK(fy_session_snapshot(session, &snapshot));
            CHECK(std::string(snapshot.commit, snapshot.commit_len) == text);
            fy_session_destroy(session);
            return;
        }
        CHECK(fy_session_page(session, 1));
    }
}
static std::string read(const std::filesystem::path &path) {
    std::ifstream file(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
}

static void test_decay_sharding_and_gc(const std::filesystem::path &root) {
    const auto decay_dir = root / "decay";
    std::filesystem::create_directories(decay_dir);
    constexpr int64_t kDay = 86400;
    int64_t now = 1700000000;

    // 1. Single-device 30-day half-life & 60-day quartering + clock-skew guard.
    UserFrequency uf_a;
    uf_a.set_clock([&] { return now; });
    CHECK(uf_a.set_device_id("dev-a"));
    CHECK(uf_a.configure(decay_dir.u8string()));
    uf_a.record("fullPinyin", "d", "电");
    auto freq = uf_a.frequencies("fullPinyin", "d");
    CHECK(std::fabs(freq["电"] - 1.0) < 1e-6);

    now += 30 * kDay;
    freq = uf_a.frequencies("fullPinyin", "d");
    CHECK(std::fabs(freq["电"] - 0.5) < 1e-3);

    now += 30 * kDay;
    freq = uf_a.frequencies("fullPinyin", "d");
    CHECK(std::fabs(freq["电"] - 0.25) < 1e-3);

    // Clock-skew guard: timestamp earlier than last_used_ts must not inflate or NaN.
    CHECK(std::fabs(windwhisper::UserFrequencyDecay::DecayScore(2.0, now + 1000, now) - 2.0) < 1e-9);

    // 2. Multi-device shard linear additivity:
    //    dev-a recorded 1.0 at t0; at t0+15d dev-b records 1.0; at t0+30d sum == 2^(-1) + 2^(-0.5).
    const auto shard_dir = root / "shards";
    std::filesystem::create_directories(shard_dir);
    int64_t t0 = 1700000000;
    int64_t t_a = t0;
    UserFrequency dev_a;
    dev_a.set_clock([&] { return t_a; });
    CHECK(dev_a.set_device_id("macos-1111"));
    CHECK(dev_a.configure(shard_dir.u8string()));
    dev_a.record("fullPinyin", "d", "电");

    int64_t t_b = t0 + 15 * kDay;
    UserFrequency dev_b;
    dev_b.set_clock([&] { return t_b; });
    CHECK(dev_b.set_device_id("win-2222"));
    CHECK(dev_b.configure(shard_dir.u8string()));
    dev_b.record("fullPinyin", "d", "电");

    // Verify at t0 + 30d on a fresh reader.
    int64_t t_check = t0 + 30 * kDay;
    UserFrequency reader;
    reader.set_clock([&] { return t_check; });
    CHECK(reader.set_device_id("ios-3333"));
    CHECK(reader.configure(shard_dir.u8string()));
    const double expected = std::exp2(-30.0 / 30.0) + std::exp2(-15.0 / 30.0);
    const double actual = reader.frequencies("fullPinyin", "d")["电"];
    CHECK(std::fabs(actual - expected) < 1e-3);

    // 3. GC pruning (< 0.05) on save after 150 days (5 half-lives -> 2^-5 = 0.03125 < 0.05).
    t_a = t0 + 150 * kDay;
    dev_a.record("fullPinyin", "d", "地");
    const std::string shard_a_contents = read(shard_dir / "user_frequency.macos-1111.tsv");
    CHECK(shard_a_contents.find("fullPinyin\td\t电\t") == std::string::npos);
    CHECK(shard_a_contents.find("fullPinyin\td\t地\t") != std::string::npos);

    // 4. Legacy 4-column user_frequency.tsv read-only migration.
    const auto legacy_dir = root / "legacy";
    std::filesystem::create_directories(legacy_dir);
    const std::string legacy_content = "fullPinyin\td\t电\t4\n";
    {
        std::ofstream out(legacy_dir / "user_frequency.tsv", std::ios::binary);
        out << legacy_content;
    }
    UserFrequency migrated;
    CHECK(migrated.set_device_id("win-9999"));
    CHECK(migrated.configure(legacy_dir.u8string()));
    CHECK(migrated.frequencies("fullPinyin", "d")["电"] > 3.5);
    migrated.record("fullPinyin", "d", "地");
    // Legacy file must remain untouched; new write goes only to device shard.
    CHECK(read(legacy_dir / "user_frequency.tsv") == legacy_content);
    CHECK(std::filesystem::exists(legacy_dir / "user_frequency.win-9999.tsv"));
    std::cout << "PASS exponential decay, multi-device sharding, GC pruning, legacy migration\n";
}

int main() {
    const auto root = std::filesystem::temp_directory_path() /
        std::filesystem::u8path("风语-frequency-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    try {
        test_decay_sharding_and_gc(root);

        const auto engine_root = root / "engine";
        const auto path = engine_root.u8string();
        std::string dictionary;
        const std::vector<std::string> words = {"的", "地", "得", "等", "大", "到", "道", "电", "点", "东", "动", "定"};
        for (size_t i = 0; i < words.size(); ++i) {
            dictionary += words[i] + "\tde\t" + std::to_string(1000 - i) + "\tpinyin\t" + std::to_string(i) + "\n";
            dictionary += words[i] + "\tda\t" + std::to_string(1000 - i) + "\tflypy\t" + std::to_string(i) + "\n";
        }
        dictionary += "的\td\t2000\tflypy\t20\n";
        auto make = [&](const char *dev = "win-test") {
            auto *engine = fy_engine_create(dictionary.data(), dictionary.size());
            CHECK(fy_engine_set_device_id(engine, dev, std::strlen(dev)));
            CHECK(fy_engine_set_user_data_path(engine, path.data(), path.size()));
            return engine;
        };
        auto *engine = make();
        auto *other = make();
        for (const char *schema : {"fullPinyin", "flypyPhonetic", "flypyShape"}) {
            CHECK(first(engine, schema) == "的");
            choose(engine, schema, "电"); // Second-page candidate, below an exact shape code.
            CHECK(first(engine, schema) == "电");
            CHECK(first(other, schema) == "电");
            if (std::strcmp(schema, "flypyShape") != 0) CHECK(first(engine, schema, "de") == "的");
            choose(other, schema, "地");
            CHECK(first(engine, schema) == "地"); // Equal counts retain base order.
            choose(engine, schema, "電", true);
            CHECK(first(engine, schema) == "电");
            CHECK(first(engine, schema, "d", true) == "電");
            auto *restored = make();
            CHECK(first(restored, schema) == "电");
            fy_engine_destroy(restored);
            const auto shard_file = engine_root / "user_frequency.win-test.tsv";
            const auto before = read(shard_file);
            auto *session = fy_session_create(engine);
            CHECK(fy_session_select_schema(session, schema, std::strlen(schema)));
            type(session, "d");
            CHECK(!fy_session_select_candidate(session, 9999));
            CHECK(fy_session_process_key(session, 0xFF1B, 0));
            type(session, "vvvvvv");
            CHECK(fy_session_process_key(session, 0xFF0D, 0));
            CHECK(read(shard_file) == before);
            fy_session_destroy(session);
            std::cout << "PASS learning " << schema << '\n';
        }
        // Two independent engine instances sharing device_id, mirroring concurrent TSF hosts.
        std::thread a([&] { for (int i = 0; i < 10; ++i) choose(engine, "fullPinyin", "电"); });
        std::thread b([&] { for (int i = 0; i < 10; ++i) choose(other, "fullPinyin", "电"); });
        a.join(); b.join();
        const std::string shard_after = read(engine_root / "user_frequency.win-test.tsv");
        CHECK(shard_after.find("fullPinyin\td\t电\t22") != std::string::npos);
        CHECK(first(engine, "flypy", "d") == "电"); // Legacy shape alias shares history.

        // Remote shard hot-reload via fy_engine_reload_user_frequency.
        const auto now_ts = std::chrono::duration_cast<std::chrono::seconds>(
            std::chrono::system_clock::now().time_since_epoch()).count();
        {
            std::ofstream remote(engine_root / "user_frequency.macos-remote.tsv", std::ios::binary);
            remote << "fullPinyin\td\t定\t100\t" << now_ts << '\n';
        }
        fy_engine_reload_user_frequency(engine);
        CHECK(first(engine, "fullPinyin") == "定");

        fy_engine_destroy(other);
        fy_engine_destroy(engine);
        {
            std::ofstream output(engine_root / "user_frequency.win-test.tsv", std::ios::app);
            output << "broken\nfullPinyin\td\t的\t-1\t" << now_ts
                   << "\nfullPinyin\td\t的\t99999999999999999999\t" << now_ts << '\n';
        }
        engine = make();
        CHECK(first(engine, "fullPinyin") == "定");
        fy_engine_destroy(engine);
        std::filesystem::remove_all(root);
        std::cout << "PASS persistence, concurrent writers, remote reload, malformed history, UTF-8 path\n";
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        std::filesystem::remove_all(root);
        return 1;
    }
}

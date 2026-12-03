#pragma once

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#endif

// The sidecar lock remains stable when the data file is atomically replaced.
// Windows loads one IME per application, so an in-process mutex alone loses
// selections when two applications on the same machine save concurrently.
class FrequencyFileLock {
public:
    explicit FrequencyFileLock(const std::filesystem::path &path) {
#ifdef _WIN32
        handle_ = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE,
                             FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                             OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        locked_ = handle_ != INVALID_HANDLE_VALUE &&
                  LockFileEx(handle_, LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &overlapped_);
#else
        descriptor_ = open(path.c_str(), O_CREAT | O_RDWR, 0600);
        locked_ = descriptor_ >= 0 && flock(descriptor_, LOCK_EX) == 0;
#endif
    }
    ~FrequencyFileLock() {
#ifdef _WIN32
        if (locked_) UnlockFileEx(handle_, 0, 1, 0, &overlapped_);
        if (handle_ != INVALID_HANDLE_VALUE) CloseHandle(handle_);
#else
        if (locked_) flock(descriptor_, LOCK_UN);
        if (descriptor_ >= 0) close(descriptor_);
#endif
    }
    explicit operator bool() const { return locked_; }
private:
    bool locked_ = false;
#ifdef _WIN32
    HANDLE handle_ = INVALID_HANDLE_VALUE;
    OVERLAPPED overlapped_{};
#else
    int descriptor_ = -1;
#endif
};

namespace windwhisper {

namespace detail {

constexpr std::array<double, 366> BuildDayDecay(double factor) {
    std::array<double, 366> table{};
    double value = 1.0;
    for (size_t i = 0; i < table.size(); ++i) {
        table[i] = value;
        value *= factor;
    }
    return table;
}

constexpr std::array<double, 24> BuildHourDecay(double factor) {
    std::array<double, 24> table{};
    double value = 1.0;
    for (size_t i = 0; i < table.size(); ++i) {
        table[i] = value;
        value *= factor;
    }
    return table;
}

}  // namespace detail

struct UserFrequencyDecay {
    static constexpr double kHalfLifeSeconds = 30.0 * 86400.0;
    static constexpr double kPruneThreshold = 0.05;
    static constexpr double kMaxScore = 1000000000.0;
    // 2^(-1/30) and 2^(-1/720), plus ln(2)/kHalfLifeSeconds for sub-hour remainder.
    static constexpr double kDayFactor = 0.97715996843424565;
    static constexpr double kHourFactor = 0.99903775883378300;
    static constexpr double kLn2PerSecond = 2.674615808005474e-7;

    static inline constexpr std::array<double, 366> kDayDecay =
        detail::BuildDayDecay(kDayFactor);
    static inline constexpr std::array<double, 24> kHourDecay =
        detail::BuildHourDecay(kHourFactor);

    static double DecayScore(double score, int64_t last_used_ts, int64_t now_ts) {
        if (score <= 0.0 || !std::isfinite(score)) return 0.0;
        const int64_t dt = now_ts - last_used_ts;
        if (dt <= 0) return score;
        const int64_t total_hours = dt / 3600;
        const int64_t days = total_hours / 24;
        const int64_t hours = total_hours % 24;
        const int64_t rem_secs = dt % 3600;
        if (days <= 365) {
            const double sub_hour =
                rem_secs > 0 ? (1.0 - static_cast<double>(rem_secs) * kLn2PerSecond) : 1.0;
            return score * kDayDecay[static_cast<size_t>(days)] *
                   kHourDecay[static_cast<size_t>(hours)] * sub_hour;
        }
        return score * std::exp2(-static_cast<double>(dt) / kHalfLifeSeconds);
    }

    static std::string SanitizeDeviceId(const std::string &raw) {
        std::string out;
        out.reserve(raw.size());
        for (unsigned char ch : raw) {
            if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') {
                out.push_back(static_cast<char>(ch));
                if (out.size() >= 64) break;
            }
        }
        return out.empty() ? std::string("local") : out;
    }

    static std::string FormatScore(double score) {
        char buf[64]{};
        const int written = std::snprintf(buf, sizeof(buf), "%.6f", score);
        if (written <= 0) return "0";
        std::string out(buf, static_cast<size_t>(written));
        // Guard against non-C locales using ',' as decimal separator.
        std::replace(out.begin(), out.end(), ',', '.');
        const size_t dot = out.find('.');
        if (dot != std::string::npos) {
            while (!out.empty() && out.back() == '0') out.pop_back();
            if (!out.empty() && out.back() == '.') out.pop_back();
        }
        return out.empty() ? "0" : out;
    }
};

}  // namespace windwhisper

class UserFrequency {
public:
    struct Entry {
        double score = 0.0;
        int64_t last_used_ts = 0;
    };

    void set_clock(std::function<int64_t()> clock) {
        std::lock_guard<std::mutex> guard(mutex_);
        clock_ = std::move(clock);
    }

    bool set_device_id(const std::string &device_id) {
        std::lock_guard<std::mutex> guard(mutex_);
        const std::string sanitized = windwhisper::UserFrequencyDecay::SanitizeDeviceId(device_id);
        if (sanitized == device_id_) return true;
        device_id_ = sanitized;
        if (!root_.empty()) {
            update_local_paths();
            shards_.clear();
            global_view_.clear();
            reload_locked(true);
        }
        return true;
    }

    std::string device_id() const {
        std::lock_guard<std::mutex> guard(mutex_);
        return device_id_;
    }

    std::filesystem::path local_shard_path() const {
        std::lock_guard<std::mutex> guard(mutex_);
        return local_path_;
    }

    bool configure(const std::string &directory) {
        std::lock_guard<std::mutex> guard(mutex_);
        std::error_code error;
        const auto root = std::filesystem::u8path(directory);
        std::filesystem::create_directories(root, error);
        if (error) return false;
        root_ = root;
        update_local_paths();
        shards_.clear();
        global_view_.clear();
        reload_locked(true);
        return true;
    }

    void reload_all() {
        std::lock_guard<std::mutex> guard(mutex_);
        reload_locked(true);
    }

    std::unordered_map<std::string, double> frequencies(const std::string &schema,
                                                      const std::string &code) {
        std::lock_guard<std::mutex> guard(mutex_);
        reload_locked(false);
        const int64_t now_ts = now_locked();
        std::unordered_map<std::string, double> result;
        const auto prefix = schema + '\t' + code + '\t';
        for (auto it = global_view_.lower_bound(prefix);
             it != global_view_.end() && it->first.compare(0, prefix.size(), prefix) == 0; ++it) {
            const double decayed = windwhisper::UserFrequencyDecay::DecayScore(
                it->second.score, it->second.last_used_ts, now_ts);
            if (decayed >= windwhisper::UserFrequencyDecay::kPruneThreshold) {
                result.emplace(it->first.substr(prefix.size()), decayed);
            }
        }
        return result;
    }

    void record(const std::string &schema, const std::string &code, const std::string &text) {
        if (code.empty() || text.empty() || code.find_first_of("\t\r\n") != std::string::npos ||
            text.find_first_of("\t\r\n") != std::string::npos) return;
        std::lock_guard<std::mutex> guard(mutex_);
        const int64_t now_ts = now_locked();
        const auto key = schema + '\t' + code + '\t' + text;
        if (local_path_.empty()) {
            auto &entry = global_view_[key];
            entry.score = (std::min)(
                windwhisper::UserFrequencyDecay::kMaxScore,
                windwhisper::UserFrequencyDecay::DecayScore(entry.score, entry.last_used_ts, now_ts) + 1.0);
            entry.last_used_ts = now_ts;
            return;
        }
        FrequencyFileLock file_lock(lock_path_);
        if (!file_lock) return;

        std::map<std::string, Entry> local_entries;
        std::filesystem::file_time_type ignored_stamp{};
        uintmax_t ignored_size = 0;
        if (std::filesystem::exists(local_path_)) {
            parse_file(local_path_, &local_entries, &ignored_stamp, &ignored_size);
        }

        auto &entry = local_entries[key];
        entry.score = (std::min)(
            windwhisper::UserFrequencyDecay::kMaxScore,
            windwhisper::UserFrequencyDecay::DecayScore(entry.score, entry.last_used_ts, now_ts) + 1.0);
        entry.last_used_ts = now_ts;

        // Prune stale cold entries and normalize remaining entries to now_ts.
        for (auto it = local_entries.begin(); it != local_entries.end();) {
            const double decayed = windwhisper::UserFrequencyDecay::DecayScore(
                it->second.score, it->second.last_used_ts, now_ts);
            if (decayed < windwhisper::UserFrequencyDecay::kPruneThreshold) {
                it = local_entries.erase(it);
            } else {
                it->second.score = (std::min)(windwhisper::UserFrequencyDecay::kMaxScore, decayed);
                it->second.last_used_ts = now_ts;
                ++it;
            }
        }

        auto temporary = local_path_;
        temporary += ".tmp";
        std::ofstream output(temporary, std::ios::binary | std::ios::trunc);
        if (!output) return;
        for (const auto &kv : local_entries) {
            output << kv.first << '\t'
                   << windwhisper::UserFrequencyDecay::FormatScore(kv.second.score) << '\t'
                   << kv.second.last_used_ts << '\n';
        }
        output.close();
        if (!output) return;
#ifdef _WIN32
        if (!MoveFileExW(temporary.c_str(), local_path_.c_str(),
                         MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) return;
#else
        std::error_code error;
        std::filesystem::rename(temporary, local_path_, error);
        if (error) return;
#endif
        std::error_code stat_err;
        ShardCache &local_cache = shards_[local_path_.u8string()];
        local_cache.entries = std::move(local_entries);
        local_cache.stamp = std::filesystem::last_write_time(local_path_, stat_err);
        local_cache.size = std::filesystem::file_size(local_path_, stat_err);
        reload_locked(false, true);
        rebuild_global_view_locked(now_ts);
    }

private:
    struct ShardCache {
        std::map<std::string, Entry> entries;
        std::filesystem::file_time_type stamp{};
        uintmax_t size = 0;
    };

    int64_t now_locked() const {
        if (clock_) return clock_();
        return static_cast<int64_t>(std::chrono::duration_cast<std::chrono::seconds>(
            std::chrono::system_clock::now().time_since_epoch()).count());
    }

    void update_local_paths() {
        local_path_ = root_ / std::filesystem::u8path("user_frequency." + device_id_ + ".tsv");
        lock_path_ = root_ / std::filesystem::u8path("user_frequency." + device_id_ + ".lock");
    }

    static int64_t file_time_to_unix_seconds(std::filesystem::file_time_type ftime) {
        const auto sys_now = std::chrono::system_clock::now();
        const auto file_now = std::filesystem::file_time_type::clock::now();
        const auto sys_time = sys_now + std::chrono::duration_cast<std::chrono::system_clock::duration>(ftime - file_now);
        return static_cast<int64_t>(std::chrono::duration_cast<std::chrono::seconds>(
            sys_time.time_since_epoch()).count());
    }

    static bool is_shard_filename(const std::string &name) {
        if (name == "user_frequency.tsv") return true;
        const std::string prefix = "user_frequency.";
        const std::string suffix = ".tsv";
        if (name.size() <= prefix.size() + suffix.size()) return false;
        if (name.compare(0, prefix.size(), prefix) != 0) return false;
        if (name.compare(name.size() - suffix.size(), suffix.size(), suffix) != 0) return false;
        return true;
    }

    static bool parse_file(const std::filesystem::path &path,
                           std::map<std::string, Entry> *out_entries,
                           std::filesystem::file_time_type *out_stamp,
                           uintmax_t *out_size) {
        std::error_code error;
        const auto stamp = std::filesystem::last_write_time(path, error);
        if (error) return false;
        const auto size = std::filesystem::file_size(path, error);
        if (error) return false;
        const int64_t fallback_ts = (std::max)(int64_t{0}, file_time_to_unix_seconds(stamp));

        std::ifstream input(path, std::ios::binary);
        if (!input) return false;
        std::map<std::string, Entry> loaded;
        std::string line;
        while (std::getline(input, line)) {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.empty()) continue;
            const auto first = line.find('\t');
            const auto second = first == std::string::npos ? first : line.find('\t', first + 1);
            const auto third = second == std::string::npos ? second : line.find('\t', second + 1);
            if (third == std::string::npos || first == 0 || second == first + 1 || third == second + 1) continue;
            const auto schema = line.substr(0, first);
            if (schema != "fullPinyin" && schema != "flypyShape" && schema != "flypyPhonetic") continue;
            const auto fourth = line.find('\t', third + 1);
            if (fourth != std::string::npos && line.find('\t', fourth + 1) != std::string::npos) continue;

            try {
                if (fourth == std::string::npos) {
                    // Legacy 4-column format: schema\tcode\tword\tcount
                    const auto number = line.substr(third + 1);
                    size_t used = 0;
                    const auto count = std::stoll(number, &used);
                    if (used == number.size() && count > 0 && count <= 1000000000LL) {
                        loaded[line.substr(0, third)] = Entry{static_cast<double>(count), fallback_ts};
                    }
                } else {
                    // Sharded 5-column format: schema\tcode\tword\tscore\tlast_used_ts
                    const auto score_str = line.substr(third + 1, fourth - third - 1);
                    const auto ts_str = line.substr(fourth + 1);
                    size_t score_used = 0;
                    size_t ts_used = 0;
                    const double score = std::stod(score_str, &score_used);
                    const long long ts = std::stoll(ts_str, &ts_used);
                    if (score_used == score_str.size() && ts_used == ts_str.size() &&
                        std::isfinite(score) && score > 0.0 &&
                        score <= windwhisper::UserFrequencyDecay::kMaxScore && ts >= 0) {
                        loaded[line.substr(0, third)] = Entry{score, static_cast<int64_t>(ts)};
                    }
                }
            } catch (...) {
                /* Ignore malformed rows without losing valid history. */
            }
        }
        if (!input.eof()) return false;
        *out_entries = std::move(loaded);
        *out_stamp = stamp;
        *out_size = size;
        return true;
    }

    void reload_locked(bool force_all, bool skip_local = false) {
        if (root_.empty()) return;
        std::error_code error;
        std::vector<std::filesystem::path> files;
        std::unordered_set<std::string> present;
        for (const auto &dir_entry : std::filesystem::directory_iterator(root_, error)) {
            if (error) break;
            if (!dir_entry.is_regular_file(error)) continue;
            const std::string name = dir_entry.path().filename().u8string();
            if (!is_shard_filename(name)) continue;
            files.push_back(dir_entry.path());
            present.insert(dir_entry.path().u8string());
        }
        if (error) return;

        bool changed = false;
        for (auto it = shards_.begin(); it != shards_.end();) {
            if (present.find(it->first) == present.end()) {
                it = shards_.erase(it);
                changed = true;
            } else {
                ++it;
            }
        }

        const std::string local_key = local_path_.u8string();
        for (const auto &path : files) {
            const std::string key = path.u8string();
            if (skip_local && key == local_key) continue;
            const auto stamp = std::filesystem::last_write_time(path, error);
            if (error) continue;
            const auto size = std::filesystem::file_size(path, error);
            if (error) continue;
            auto it = shards_.find(key);
            if (!force_all && it != shards_.end() && it->second.stamp == stamp && it->second.size == size) {
                continue;
            }
            // Acquire the local lock when reading our own shard outside record()
            // so concurrent local writers on Windows never collide with ifstream.
            std::unique_ptr<FrequencyFileLock> reader_lock;
            if (key == local_key && !lock_path_.empty()) {
                reader_lock = std::make_unique<FrequencyFileLock>(lock_path_);
                if (!*reader_lock) continue;
            }
            std::map<std::string, Entry> loaded;
            std::filesystem::file_time_type parsed_stamp{};
            uintmax_t parsed_size = 0;
            if (parse_file(path, &loaded, &parsed_stamp, &parsed_size)) {
                ShardCache &cache = shards_[key];
                cache.entries = std::move(loaded);
                cache.stamp = parsed_stamp;
                cache.size = parsed_size;
                changed = true;
            }
        }

        if (changed) {
            rebuild_global_view_locked(now_locked());
        }
    }

    void rebuild_global_view_locked(int64_t now_ts) {
        global_view_.clear();
        for (const auto &shard_kv : shards_) {
            for (const auto &kv : shard_kv.second.entries) {
                const double decayed = windwhisper::UserFrequencyDecay::DecayScore(
                    kv.second.score, kv.second.last_used_ts, now_ts);
                if (decayed < windwhisper::UserFrequencyDecay::kPruneThreshold) continue;
                auto &global_entry = global_view_[kv.first];
                global_entry.score = (std::min)(
                    windwhisper::UserFrequencyDecay::kMaxScore,
                    windwhisper::UserFrequencyDecay::DecayScore(
                        global_entry.score, global_entry.last_used_ts, now_ts) + decayed);
                global_entry.last_used_ts = now_ts;
            }
        }
    }

    mutable std::mutex mutex_;
    std::string device_id_ = "local";
    std::function<int64_t()> clock_;
    std::filesystem::path root_, local_path_, lock_path_;
    std::unordered_map<std::string, ShardCache> shards_;
    std::map<std::string, Entry> global_view_;
};

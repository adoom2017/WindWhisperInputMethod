#include "FengYuTextService.h"
#include "../CandidateWindow/CandidateWindow.h"
#include "../Settings/AppearanceSettingsDialog.h"
#include "../Settings/AppModeRules.h"
#include "../Settings/CustomPhraseEditor.h"
#include "../Settings/CustomPhraseStore.h"
#include "../Settings/CustomPhraseSync.h"
#include "../Settings/SettingsStore.h"
#include "WindowsKeyMapper.h"
#include "InputModeIcon.h"
#include "fy_engine.h"

#ifdef _WIN32
#include <ctffunc.h>
#include <olectl.h>
#include <algorithm>
#include <cstring>
#include <fstream>
#include <filesystem>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <string_view>
#include <thread>
#include <optional>
#include <string>
#include <strsafe.h>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {
volatile LONG g_object_count = 0;
volatile LONG g_server_lock_count = 0;

constexpr wchar_t kSettingsPath[] = L"Software\\WindWhisper\\InputMethod";
constexpr wchar_t kSchemaValue[] = L"Schema";
// "FullWidth" used to follow the Chinese/English mode toggle; width is now an
// independent setting that defaults to half-width, so it uses a fresh value.
constexpr wchar_t kFullWidthValue[] = L"CharacterFullWidth";
constexpr wchar_t kAsciiPunctuationValue[] = L"AsciiPunctuation";

// Per-key Chinese punctuation: menu id, registry value, engine option and
// the FyPunctuationOptions field it mirrors.
struct PunctuationToggle {
    UINT command;
    const wchar_t *value;
    const char *option;
    const wchar_t *label;
    bool FyPunctuationOptions::*field;
};
constexpr PunctuationToggle kPunctuationToggles[] = {
    {152, L"PunctuationBracket", "punct_bracket", L"[ ] 输出【】",
     &FyPunctuationOptions::bracket},
    {153, L"PunctuationAngle", "punct_angle", L"< > 输出《》",
     &FyPunctuationOptions::angle},
    {154, L"PunctuationBackslash", "punct_backslash", L"\\ 输出、",
     &FyPunctuationOptions::backslash},
    {155, L"PunctuationCaret", "punct_caret", L"^ 输出……",
     &FyPunctuationOptions::caret},
    {156, L"PunctuationUnderscore", "punct_underscore", L"_ 输出——",
     &FyPunctuationOptions::underscore},
    {157, L"PunctuationYuan", "punct_yuan", L"$ 输出￥",
     &FyPunctuationOptions::yuan},
};

const PunctuationToggle *FindPunctuationToggle(UINT command) {
    for (const auto &toggle : kPunctuationToggles) {
        if (toggle.command == command) return &toggle;
    }
    return nullptr;
}
constexpr wchar_t kTraditionalValue[] = L"Traditional";
constexpr wchar_t kCandidateLightThemeValue[] = L"CandidateLightTheme";
constexpr wchar_t kFlypyShapeDisplayName[] = L"小鹤音形";

bool ReadConfiguredBool(const wchar_t *name, bool fallback) {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kSettingsPath, 0, KEY_READ, &key) !=
        ERROR_SUCCESS) {
        return fallback;
    }
    DWORD value = fallback ? 1 : 0;
    DWORD type = 0;
    DWORD bytes = sizeof(value);
    const LONG result = RegQueryValueExW(
        key, name, nullptr, &type, reinterpret_cast<BYTE *>(&value), &bytes);
    RegCloseKey(key);
    return result == ERROR_SUCCESS && type == REG_DWORD ? value != 0 : fallback;
}

bool WriteConfiguredBool(const wchar_t *name, bool value) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kSettingsPath, 0, nullptr, 0,
                        KEY_WRITE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const DWORD stored = value ? 1 : 0;
    const LONG result = RegSetValueExW(
        key, name, 0, REG_DWORD, reinterpret_cast<const BYTE *>(&stored),
        sizeof(stored));
    RegCloseKey(key);
    return result == ERROR_SUCCESS;
}

std::string ReadConfiguredSchema() {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kSettingsPath, 0, KEY_READ, &key) !=
        ERROR_SUCCESS) {
        return "flypyShape";
    }
    wchar_t value[64]{};
    DWORD type = 0;
    DWORD bytes = sizeof(value);
    const LONG result = RegQueryValueExW(
        key, kSchemaValue, nullptr, &type, reinterpret_cast<BYTE *>(value),
        &bytes);
    RegCloseKey(key);
    if (result != ERROR_SUCCESS || type != REG_SZ || value[0] == L'\0') {
        return "flypyShape";
    }
    if (wcscmp(value, L"flypyPhonetic") == 0) return "flypyPhonetic";
    if (wcscmp(value, L"fullPinyin") == 0) return "fullPinyin";
    if (wcscmp(value, L"flypyShape") == 0) return "flypyShape";
    return "flypyShape";
}

bool WriteConfiguredSchema(const char *schema) {
    if (!schema || (std::strcmp(schema, "flypyShape") != 0 &&
                    std::strcmp(schema, "flypyPhonetic") != 0 &&
                    std::strcmp(schema, "fullPinyin") != 0)) {
        return false;
    }
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                           schema, -1, nullptr, 0);
    if (length <= 0) return false;
    std::wstring wide(static_cast<size_t>(length), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, schema, -1,
                            wide.data(), length) != length) {
        return false;
    }
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kSettingsPath, 0, nullptr, 0,
                        KEY_WRITE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
        return false;
    }
    const LONG result = RegSetValueExW(
        key, kSchemaValue, 0, REG_SZ, reinterpret_cast<const BYTE *>(wide.c_str()),
        static_cast<DWORD>(wide.size() * sizeof(wchar_t)));
    RegCloseKey(key);
    return result == ERROR_SUCCESS;
}

HICON CreateInputModeIcon(bool ascii_mode) {
    const int width = (std::max)(16, GetSystemMetrics(SM_CXSMICON));
    const int height = (std::max)(16, GetSystemMetrics(SM_CYSMICON));
    return fengyu::CreateInputModeIcon(ascii_mode, fengyu::ReadInputModeIconColor(),
                                       width, height);
}

void DebugLog(const char *event, HRESULT result = S_OK, WPARAM virtual_key = 0,
              BOOL eaten = FALSE) {
#if !defined(NDEBUG)
    wchar_t local_app_data[32768]{};
    const DWORD length = GetEnvironmentVariableW(
        L"LOCALAPPDATA", local_app_data,
        static_cast<DWORD>(std::size(local_app_data)));
    if (length == 0 || length >= std::size(local_app_data)) {
        return;
    }
    std::wstring directory(local_app_data, length);
    directory += L"\\WindWhisper\\InputMethod";
    const auto parent = directory.substr(0, directory.find_last_of(L'\\'));
    CreateDirectoryW(parent.c_str(), nullptr);
    CreateDirectoryW(directory.c_str(), nullptr);
    const std::wstring path = directory + L"\\tsf-debug.log";
    HANDLE file = CreateFileW(path.c_str(), FILE_APPEND_DATA,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                              OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return;
    }
    char line[256]{};
    _snprintf_s(line, sizeof(line), _TRUNCATE,
                "%s hr=0x%08lX vk=%llu eaten=%d\r\n", event,
                static_cast<unsigned long>(result),
                static_cast<unsigned long long>(virtual_key), eaten ? 1 : 0);
    DWORD written = 0;
    WriteFile(file, line, static_cast<DWORD>(std::strlen(line)), &written,
              nullptr);
    CloseHandle(file);
#else
    // Per-keystroke file I/O is intentionally disabled in production builds.
    // The debug build retains the detailed TSF trace for diagnostics.
    (void)event;
    (void)result;
    (void)virtual_key;
    (void)eaten;
#endif
}

std::wstring Utf8ToWide(const char *text, size_t length) {
    if (!text || length == 0 || length > static_cast<size_t>(INT_MAX)) {
        return {};
    }
    const int wide_length = MultiByteToWideChar(
        CP_UTF8, MB_ERR_INVALID_CHARS, text, static_cast<int>(length), nullptr, 0);
    if (wide_length <= 0) {
        return {};
    }
    std::wstring result(static_cast<size_t>(wide_length), L'\0');
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text,
                            static_cast<int>(length), result.data(),
                            wide_length) != wide_length) {
        return {};
    }
    return result;
}

bool KeyStateDown(int virtual_key) {
    return (GetKeyState(virtual_key) & 0x8000) != 0;
}

std::string LoadBundledDictionary() {
    HMODULE module = nullptr;
    if (!GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&LoadBundledDictionary), &module)) {
        DebugLog("dictionary-module", HRESULT_FROM_WIN32(GetLastError()));
        return {};
    }
    wchar_t path[MAX_PATH * 4]{};
    const DWORD length = GetModuleFileNameW(module, path,
                                             static_cast<DWORD>(std::size(path)));
    if (length == 0 || length >= std::size(path)) {
        DebugLog("dictionary-path", HRESULT_FROM_WIN32(GetLastError()));
        return {};
    }
    const std::filesystem::path dictionary_path(path, path + length);
    const std::filesystem::path sibling =
        dictionary_path.parent_path() / L"fy.dict.yaml";
    std::ifstream file(sibling, std::ios::binary);
    if (!file) {
        DebugLog("dictionary-open", HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND));
        return {};
    }
    file.seekg(0, std::ios::end);
    const std::streamoff size = file.tellg();
    if (size <= 0) {
        DebugLog("dictionary-size", E_FAIL);
        return {};
    }
    std::string contents(static_cast<size_t>(size), '\0');
    file.seekg(0, std::ios::beg);
    file.read(contents.data(), static_cast<std::streamsize>(contents.size()));
    if (!file) {
        DebugLog("dictionary-read", E_FAIL);
        return {};
    }
    // Preserve the macOS user-dictionary contract.  Each custom row is
    // normalized to the same consolidated format and receives a very high
    // weight, without ever putting its text in diagnostics.
    wchar_t local_app_data[32768]{};
    const DWORD local_length = GetEnvironmentVariableW(
        L"LOCALAPPDATA", local_app_data, static_cast<DWORD>(std::size(local_app_data)));
    if (local_length > 0 && local_length < std::size(local_app_data)) {
        const std::filesystem::path custom_path = fengyu::CustomPhraseFilePath();
        fengyu::CustomPhraseDocument custom_doc;
        if (fengyu::LoadCustomPhrases(custom_path, &custom_doc, nullptr)) {
            int order = 1000000000;
            for (const fengyu::CustomPhrase &entry : custom_doc.entries) {
                const int utf8_len = WideCharToMultiByte(
                    CP_UTF8, WC_ERR_INVALID_CHARS, entry.text.data(),
                    static_cast<int>(entry.text.size()), nullptr, 0, nullptr, nullptr);
                if (utf8_len <= 0) continue;
                std::string utf8_text(static_cast<size_t>(utf8_len), '\0');
                if (WideCharToMultiByte(
                        CP_UTF8, WC_ERR_INVALID_CHARS, entry.text.data(),
                        static_cast<int>(entry.text.size()), utf8_text.data(),
                        utf8_len, nullptr, nullptr) != utf8_len) {
                    continue;
                }
                const std::string weight =
                    entry.weight ? std::to_string(*entry.weight) : "3000000";
                contents += utf8_text + "\t" + entry.code + "\t" + weight +
                            "\tcustom\t" + std::to_string(order++) + "\n";
            }
        }
    }
    DebugLog("dictionary-loaded", S_OK,
             static_cast<WPARAM>(std::min<size_t>(contents.size(), UINT_MAX)));
    return contents;
}
}

struct FengYuContextSession {
    FengYuContextSession(ITfContext *value, fy_engine *engine,
                         CandidateWindow *window, const char *schema)
        : context(value), session(fy_session_create(engine)),
          candidate_window(window) {
        context->AddRef();
        if (session) {
            fy_session_select_schema(session, schema, std::strlen(schema));
        }
    }

    ~FengYuContextSession() {
        if (composition) {
            composition->Release();
        }
        fy_session_destroy(session);
        context->Release();
    }

    ITfContext *context = nullptr;
    fy_session *session = nullptr;
    ITfComposition *composition = nullptr;
    CandidateWindow *candidate_window = nullptr;
};

class UserDataWatcher {
public:
    UserDataWatcher(std::filesystem::path directory,
                    std::wstring local_shard_filename,
                    std::function<void()> on_remote_change)
        : local_shard_filename_(std::move(local_shard_filename)),
          on_remote_change_(std::move(on_remote_change)) {
        if (directory.empty()) return;
        std::error_code error;
        std::filesystem::create_directories(directory, error);
        stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        io_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        dir_handle_ = CreateFileW(
            directory.c_str(), FILE_LIST_DIRECTORY,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, nullptr);
        if (!stop_event_ || !io_event_ || dir_handle_ == INVALID_HANDLE_VALUE) {
            CleanupHandles();
            return;
        }
        thread_ = std::thread([this] { Run(); });
    }

    ~UserDataWatcher() { Stop(); }

    void Stop() {
        if (stop_event_) SetEvent(stop_event_);
        if (dir_handle_ != INVALID_HANDLE_VALUE) CancelIoEx(dir_handle_, nullptr);
        if (thread_.joinable()) thread_.join();
        CleanupHandles();
    }

private:
    void CleanupHandles() {
        if (dir_handle_ != INVALID_HANDLE_VALUE) {
            CloseHandle(dir_handle_);
            dir_handle_ = INVALID_HANDLE_VALUE;
        }
        if (io_event_) {
            CloseHandle(io_event_);
            io_event_ = nullptr;
        }
        if (stop_event_) {
            CloseHandle(stop_event_);
            stop_event_ = nullptr;
        }
    }

    static bool EndsWith(std::wstring_view str, std::wstring_view suffix) {
        return str.size() >= suffix.size() &&
               str.compare(str.size() - suffix.size(), suffix.size(), suffix) == 0;
    }

    static bool StartsWith(std::wstring_view str, std::wstring_view prefix) {
        return str.size() >= prefix.size() &&
               str.compare(0, prefix.size(), prefix) == 0;
    }

    void Run() {
        alignas(DWORD) unsigned char buffer[8192]{};
        while (WaitForSingleObject(stop_event_, 0) == WAIT_TIMEOUT) {
            ResetEvent(io_event_);
            OVERLAPPED overlapped{};
            overlapped.hEvent = io_event_;
            DWORD bytes = 0;
            const BOOL issued = ReadDirectoryChangesW(
                dir_handle_, buffer, sizeof(buffer), FALSE,
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE |
                    FILE_NOTIFY_CHANGE_SIZE,
                &bytes, &overlapped, nullptr);
            if (!issued && GetLastError() != ERROR_IO_PENDING) break;

            HANDLE waits[2] = {stop_event_, io_event_};
            const DWORD waited = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
            if (waited != WAIT_OBJECT_0 + 1) break;
            if (!GetOverlappedResult(dir_handle_, &overlapped, &bytes, FALSE)) break;

            bool should_reload = false;
            size_t offset = 0;
            while (offset < bytes) {
                const auto *info =
                    reinterpret_cast<const FILE_NOTIFY_INFORMATION *>(buffer + offset);
                std::wstring_view name(
                    info->FileName, info->FileNameLength / sizeof(wchar_t));
                if (StartsWith(name, L"user_frequency.") &&
                    EndsWith(name, L".tsv") &&
                    name != local_shard_filename_) {
                    should_reload = true;
                    break;
                }
                if (info->NextEntryOffset == 0) break;
                offset += info->NextEntryOffset;
            }
            if (should_reload && on_remote_change_) {
                on_remote_change_();
            }
        }
    }

    std::wstring local_shard_filename_;
    std::function<void()> on_remote_change_;
    HANDLE dir_handle_ = INVALID_HANDLE_VALUE;
    HANDLE stop_event_ = nullptr;
    HANDLE io_event_ = nullptr;
    std::thread thread_;
};

class FengYuTextServiceState {
public:
    FengYuTextServiceState() {
        schema_ = ReadConfiguredSchema();
        device_id_ = fengyu::DeviceId();
        BeginEngineLoad();
        RestartUserDataWatcher();
    }

    void RestartUserDataWatcher() {
        const std::filesystem::path user_data_dir =
            fengyu::CustomPhraseFilePath().parent_path();
        if (user_data_dir == watched_data_dir_ && user_data_watcher_) return;
        user_data_watcher_.reset();
        watched_data_dir_ = user_data_dir;
        if (!user_data_dir.empty()) {
            const std::wstring local_name =
                L"user_frequency." + fengyu::Utf8ToWideString(device_id_) + L".tsv";
            user_data_watcher_ = std::make_unique<UserDataWatcher>(
                user_data_dir, local_name, [this] { ReloadUserFrequencyIfReady(); });
        }
    }

    void EnsureDataDirectoryCurrent() {
        const std::filesystem::path current =
            fengyu::CustomPhraseFilePath().parent_path();
        if (current != watched_data_dir_) {
            RestartUserDataWatcher();
            ReloadDictionary();
        }
    }

    ~FengYuTextServiceState() {
        user_data_watcher_.reset();
        std::lock_guard<std::mutex> guard(engine_mutex_);
        if (engine_future_.valid()) {
            try {
                if (!engine_) engine_ = engine_future_.get();
            } catch (...) {}
        }
        fy_engine_destroy(engine_);
        engine_ = nullptr;
    }

    void BeginEngineLoad() {
        custom_phrase_timestamp_ = CustomPhraseTimestamp();
        const std::string device_id = device_id_;
        // TSF creates the text service while new UI (for example Win+R) is
        // being opened. Parse the large dictionary away from that UI thread.
        engine_future_ = std::async(std::launch::async, [device_id] {
            try {
                const std::string dictionary = LoadBundledDictionary();
                const auto user_data = fengyu::CustomPhraseFilePath().parent_path().u8string();
                auto *engine = fy_engine_create(dictionary.data(), dictionary.size());
                if (engine) {
                    fy_engine_set_device_id(engine, device_id.data(), device_id.size());
                    if (!fy_engine_set_user_data_path(engine, user_data.data(), user_data.size())) {
                        DebugLog("user-frequency-storage-unavailable", E_FAIL);
                    }
                }
                return engine;
            } catch (...) {
                return static_cast<fy_engine *>(nullptr);
            }
        });
    }

    bool CustomPhrasesChanged() const {
        return custom_phrase_timestamp_ != CustomPhraseTimestamp();
    }

    void ReloadDictionary() {
        candidate_window_.Hide();
        sessions_.clear();
        ResolveEngine();
        {
            std::lock_guard<std::mutex> guard(engine_mutex_);
            fy_engine_destroy(engine_);
            engine_ = nullptr;
        }
        BeginEngineLoad();
    }

    void ReloadUserFrequencyIfReady() {
        std::lock_guard<std::mutex> guard(engine_mutex_);
        if (engine_) {
            fy_engine_reload_user_frequency(engine_);
        }
    }

    void ReloadSchema() { schema_ = ReadConfiguredSchema(); }
    const char *schema() const { return schema_.c_str(); }
    void SetCandidateTheme(bool light) {
        candidate_window_.SetTheme(light ? CandidateWindowTheme::Light
                                         : CandidateWindowTheme::Dark);
    }
    void SetCandidateAppearance(const fengyu::CandidateAppearance &appearance) {
        candidate_window_.SetAppearance(appearance);
    }
    void SetCandidateCallbacks(std::function<void(size_t)> on_select,
                               std::function<void(int)> on_page) {
        candidate_window_.SetActionCallbacks(std::move(on_select),
                                             std::move(on_page));
    }
    void SetPreferences(bool full_width, const FyPunctuationOptions &punctuation,
                        bool traditional, bool auto_pair_punct) {
        full_width_ = full_width;
        punctuation_ = punctuation;
        traditional_ = traditional;
        auto_pair_punct_ = auto_pair_punct;
        for (const auto &entry : sessions_) ApplyPreferences(entry.second->session);
    }

    void ApplyPreferences(fy_session *session) const {
        if (!session) return;
        fy_session_set_option(session, "full_shape", 10, full_width_ ? 1 : 0);
        fy_session_set_option(session, "ascii_punct", 11,
                              punctuation_.chinese ? 0 : 1);
        fy_session_set_option(session, "auto_pair_punct", 15,
                              auto_pair_punct_ ? 1 : 0);
        for (const auto &toggle : kPunctuationToggles) {
            fy_session_set_option(session, toggle.option, strlen(toggle.option),
                                  punctuation_.*toggle.field ? 1 : 0);
        }
        fy_session_set_option(session, "traditional", 11, traditional_ ? 1 : 0);
    }

    void NoteHostChar(ITfContext *context, char character) {
        if (!context) return;
        if (const auto session = Find(context)) {
            fy_session_note_host_text(session->session, &character,
                                      character ? 1 : 0);
            pending_host_chars_.erase(context);
            return;
        }
        if (character != '\0') {
            pending_host_chars_[context] = character;
        } else {
            pending_host_chars_.erase(context);
        }
    }

    ~FengYuTextServiceState() {
        candidate_window_.Hide();
        sessions_.clear();
        ResolveEngine();
        fy_engine_destroy(engine_);
    }

    std::shared_ptr<FengYuContextSession> Find(ITfContext *context) const {
        const auto found = sessions_.find(context);
        return found == sessions_.end() ? nullptr : found->second;
    }

    bool HasActiveComposition() const {
        for (const auto &entry : sessions_) {
            const auto &session = entry.second;
            if (!session) continue;
            if (session->composition != nullptr) return true;
            if (session->session) {
                fy_snapshot snapshot{};
                if (fy_session_snapshot(session->session, &snapshot) &&
                    snapshot.is_composing) {
                    return true;
                }
            }
        }
        return false;
    }

    std::shared_ptr<FengYuContextSession> GetOrCreate(ITfContext *context) {
        if (auto existing = Find(context)) {
            return existing;
        }
        if (!ResolveEngine()) {
            return nullptr;
        }
        auto created = std::make_shared<FengYuContextSession>(
            context, engine_, &candidate_window_, schema_.c_str());
        if (!created->session) {
            return nullptr;
        }
        ApplyPreferences(created->session);
        const auto pending = pending_host_chars_.find(context);
        if (pending != pending_host_chars_.end()) {
            const char ch = pending->second;
            fy_session_note_host_text(created->session, &ch, ch ? 1 : 0);
            pending_host_chars_.erase(pending);
        }
        sessions_.emplace(context, created);
        return created;
    }

    std::shared_ptr<FengYuContextSession> Remove(ITfContext *context) {
        pending_host_chars_.erase(context);
        const auto found = sessions_.find(context);
        if (found == sessions_.end()) {
            return nullptr;
        }
        auto removed = found->second;
        sessions_.erase(found);
        return removed;
    }

    std::vector<std::shared_ptr<FengYuContextSession>> Drain() {
        pending_host_chars_.clear();
        std::vector<std::shared_ptr<FengYuContextSession>> result;
        result.reserve(sessions_.size());
        for (auto &entry : sessions_) {
            result.push_back(std::move(entry.second));
        }
        sessions_.clear();
        return result;
    }

private:
    static std::optional<std::filesystem::file_time_type>
    CustomPhraseTimestamp() {
        std::error_code error;
        const auto path = fengyu::CustomPhraseFilePath();
        if (path.empty()) return std::nullopt;
        std::optional<std::filesystem::file_time_type> latest;
        if (std::filesystem::exists(path, error) && !error) {
            const auto ts = std::filesystem::last_write_time(path, error);
            if (!error) latest = ts;
        }
        for (const auto &entry : std::filesystem::directory_iterator(path.parent_path(), error)) {
            if (error) break;
            if (!entry.is_regular_file(error)) continue;
            if (fengyu::IsCustomWordsConflictFilename(entry.path().filename().u8string())) {
                const auto ts = std::filesystem::last_write_time(entry.path(), error);
                if (!error && (!latest || ts > *latest)) latest = ts;
            }
        }
        return latest;
    }

    fy_engine *ResolveEngine() {
        std::lock_guard<std::mutex> guard(engine_mutex_);
        if (!engine_ && engine_future_.valid()) {
            try {
                engine_ = engine_future_.get();
            } catch (...) {
                engine_ = nullptr;
            }
        }
        return engine_;
    }

    std::mutex engine_mutex_;
    fy_engine *engine_ = nullptr;
    std::future<fy_engine *> engine_future_;
    std::string device_id_;
    std::filesystem::path watched_data_dir_;
    std::unique_ptr<UserDataWatcher> user_data_watcher_;
    std::optional<std::filesystem::file_time_type> custom_phrase_timestamp_;
    std::unordered_map<ITfContext *, std::shared_ptr<FengYuContextSession>> sessions_;
    std::unordered_map<ITfContext *, char> pending_host_chars_;
    CandidateWindow candidate_window_;
    std::string schema_ = "flypyShape";
    bool full_width_ = false;
    FyPunctuationOptions punctuation_;
    bool auto_pair_punct_ = false;
    bool traditional_ = false;
};

class FengYuConfigureFunction final : public ITfFnConfigure {
public:
    FengYuConfigureFunction() { InterlockedIncrement(&g_object_count); }
    ~FengYuConfigureFunction() { InterlockedDecrement(&g_object_count); }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) return E_POINTER;
        *object = nullptr;
        if (riid == IID_IUnknown || riid == IID_ITfFunction ||
            riid == IID_ITfFnConfigure) {
            *object = static_cast<ITfFnConfigure *>(this);
            AddRef();
            return S_OK;
        }
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&refs_);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = InterlockedDecrement(&refs_);
        if (refs == 0) delete this;
        return refs;
    }

    HRESULT STDMETHODCALLTYPE GetDisplayName(BSTR *name) override {
        if (!name) return E_POINTER;
        *name = SysAllocString(L"风语输入法设置");
        return *name ? S_OK : E_OUTOFMEMORY;
    }

    HRESULT STDMETHODCALLTYPE Show(HWND parent, LANGID, REFGUID) override {
        int selected = 0;
        if (!ShowSelectionWindow(parent, &selected)) return S_FALSE;
        const char *schema = selected == 100 ? "flypyShape"
                               : selected == 101 ? "flypyPhonetic"
                                                 : selected == 102 ? "fullPinyin" : nullptr;
        if (!schema) return S_FALSE;
        const bool saved = WriteConfiguredSchema(schema);
        DebugLog(selected == 100 ? "schema-config-flypy-shape"
                 : selected == 101 ? "schema-config-flypy-phonetic"
                                    : "schema-config-full-pinyin",
                 saved ? S_OK : E_FAIL);
        return saved ? S_OK : E_FAIL;
    }

private:
    struct WindowState {
        int selected = 100;
        bool done = false;
        bool accepted = false;
    };

    static LRESULT CALLBACK WindowProc(HWND window, UINT message,
                                       WPARAM wparam, LPARAM lparam) {
        auto *state = reinterpret_cast<WindowState *>(
            GetWindowLongPtrW(window, GWLP_USERDATA));
        if (message == WM_NCCREATE) {
            const auto *create = reinterpret_cast<const CREATESTRUCTW *>(lparam);
            state = reinterpret_cast<WindowState *>(create->lpCreateParams);
            SetWindowLongPtrW(window, GWLP_USERDATA,
                              reinterpret_cast<LONG_PTR>(state));
        }
        if (message == WM_COMMAND && state) {
            const int id = LOWORD(wparam);
            if (id == 100 || id == 101 || id == 102) {
                state->selected = id;
                for (const int option : {100, 101, 102}) {
                    const HWND button = GetDlgItem(window, option);
                    SendMessageW(button, BM_SETCHECK,
                                 option == id ? BST_CHECKED : BST_UNCHECKED, 0);
                }
            } else if (id == IDOK) {
                state->accepted = true;
                state->done = true;
                DestroyWindow(window);
            } else if (id == IDCANCEL) {
                state->done = true;
                DestroyWindow(window);
            }
        } else if (message == WM_CLOSE && state) {
            state->done = true;
            DestroyWindow(window);
        }
        return DefWindowProcW(window, message, wparam, lparam);
    }

    static bool ShowSelectionWindow(HWND parent, int *selected) {
        if (!selected) return false;
        static const wchar_t kClassName[] = L"WindWhisperConfigureWindow";
        static ATOM atom = 0;
        if (!atom) {
            WNDCLASSW klass{};
            klass.lpfnWndProc = WindowProc;
            klass.hInstance = GetModuleHandleW(nullptr);
            klass.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(IDC_ARROW));
            klass.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
            klass.lpszClassName = kClassName;
            atom = RegisterClassW(&klass);
            if (!atom && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;
        }
        WindowState state;
        const HWND window = CreateWindowExW(
            WS_EX_DLGMODALFRAME, kClassName, L"风语输入法设置",
            WS_CAPTION | WS_SYSMENU, CW_USEDEFAULT, CW_USEDEFAULT, 420, 250,
            parent, nullptr, GetModuleHandleW(nullptr), &state);
        if (!window) return false;
        CreateWindowW(L"STATIC", L"选择输入方案（保存后切换到其他应用即可生效）：",
                      WS_CHILD | WS_VISIBLE, 20, 18, 370, 24, window, nullptr,
                      GetModuleHandleW(nullptr), nullptr);
        for (const auto &option : {
                 std::pair<int, const wchar_t *>{100, kFlypyShapeDisplayName},
                 std::pair<int, const wchar_t *>{101, L"小鹤双拼"},
                 std::pair<int, const wchar_t *>{102, L"全拼"}}) {
            const HWND button = CreateWindowW(
                L"BUTTON", option.second,
                WS_CHILD | WS_VISIBLE | BS_AUTORADIOBUTTON |
                    (option.first == 100 ? WS_GROUP : 0),
                32, 50 + (option.first - 100) * 32, 300, 26, window,
                reinterpret_cast<HMENU>(static_cast<INT_PTR>(option.first)),
                GetModuleHandleW(nullptr), nullptr);
            SendMessageW(button, BM_SETCHECK,
                         option.first == state.selected ? BST_CHECKED : BST_UNCHECKED, 0);
        }
        CreateWindowW(L"BUTTON", L"确定", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                      220, 170, 80, 28, window,
                      reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDOK)),
                      GetModuleHandleW(nullptr), nullptr);
        CreateWindowW(L"BUTTON", L"取消", WS_CHILD | WS_VISIBLE,
                      310, 170, 80, 28, window,
                      reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDCANCEL)),
                      GetModuleHandleW(nullptr), nullptr);
        if (parent) EnableWindow(parent, FALSE);
        ShowWindow(window, SW_SHOW);
        UpdateWindow(window);
        MSG message{};
        while (!state.done && GetMessageW(&message, nullptr, 0, 0) > 0) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        if (parent) EnableWindow(parent, TRUE);
        if (state.accepted) *selected = state.selected;
        return state.accepted;
    }

    LONG refs_ = 1;
};

class FengYuLanguageBarButton final : public ITfLangBarItemButton,
                                      public ITfSource {
public:
    explicit FengYuLanguageBarButton(FengYuTextService *service)
        : service_(service) {
        InterlockedIncrement(&g_object_count);
    }
    ~FengYuLanguageBarButton() {
        StopThemeNotifications();
        if (sink_) sink_->Release();
        InterlockedDecrement(&g_object_count);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) return E_POINTER;
        *object = nullptr;
        if (riid == IID_IUnknown || riid == IID_ITfLangBarItem ||
            riid == IID_ITfLangBarItemButton) {
            *object = static_cast<ITfLangBarItemButton *>(this);
        } else if (riid == IID_ITfSource) {
            *object = static_cast<ITfSource *>(this);
        } else {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs_); }
    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = InterlockedDecrement(&refs_);
        if (refs == 0) delete this;
        return refs;
    }
    HRESULT STDMETHODCALLTYPE GetInfo(TF_LANGBARITEMINFO *info) override {
        if (!info) return E_POINTER;
        ZeroMemory(info, sizeof(*info));
        info->clsidService = CLSID_FengYuTextService;
        // Windows 8 and later only surface the first language-bar item whose
        // guidItem is GUID_LBI_INPUTMODE in the modern taskbar input
        // indicator.  A private GUID is silently ignored there, even though
        // the item can be seen in the legacy floating language bar.
        info->guidItem = GUID_LBI_INPUTMODE;
        // dwStyle only accepts TF_LBI_STYLE_* values. TF_LBI_ICON/TEXT/
        // TOOLTIP are OnUpdate masks and overlap the low style bits; placing
        // them here accidentally marks the item hidden and is rejected by
        // AddItem on Windows 11.
        // Use a command button so OnClick receives both left and right clicks.
        // A pure BTN_MENU item routes every click to InitMenu and therefore
        // cannot use left click for the Chinese/English mode switch.
        // GetIcon supplies the taskbar-theme color explicitly. Do not ask
        // the legacy language bar to recolor an already themed alpha icon.
        info->dwStyle = TF_LBI_STYLE_SHOWNINTRAY | TF_LBI_STYLE_BTN_BUTTON;
        info->ulSort = 0;
        StringCchCopyW(info->szDescription, TF_LBI_DESC_MAXLEN,
                       L"风语输入法中英文切换与设置");
        DebugLog("language-bar-get-info");
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetStatus(DWORD *status) override {
        if (!status) return E_POINTER;
        *status = 0;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Show(BOOL) override {
        if (sink_) sink_->OnUpdate(TF_LBI_STATUS);
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetTooltipString(BSTR *tooltip) override {
        if (!tooltip) return E_POINTER;
        *tooltip = SysAllocString(IsAsciiMode()
                                      ? L"风语输入法：英文模式（左键切换，右键设置）"
                                      : L"风语输入法：中文模式（左键切换，右键设置）");
        return *tooltip ? S_OK : E_OUTOFMEMORY;
    }
    HRESULT STDMETHODCALLTYPE OnClick(
        TfLBIClick click, POINT point, const RECT *) override {
        DebugLog(click == TF_LBI_CLK_LEFT ? "language-bar-left-click"
                                          : "language-bar-right-click");
        if (click == TF_LBI_CLK_LEFT) {
            return service_ ? service_->ToggleInputModeFromLanguageBar() : E_FAIL;
        }
        if (click != TF_LBI_CLK_RIGHT) return S_FALSE;
        if (service_) service_->ReloadAppRulesIfChanged();

        HMENU menu = CreatePopupMenu();
        HMENU schemes = CreatePopupMenu();
        HMENU widths = CreatePopupMenu();
        HMENU punctuation = CreatePopupMenu();
        HMENU scripts = CreatePopupMenu();
        HMENU candidate_menu = CreatePopupMenu();
        HMENU app_mode_menu = CreatePopupMenu();
        if (!menu || !schemes || !widths || !punctuation || !scripts ||
            !candidate_menu || !app_mode_menu) {
            if (app_mode_menu) DestroyMenu(app_mode_menu);
            if (candidate_menu) DestroyMenu(candidate_menu);
            if (scripts) DestroyMenu(scripts);
            if (punctuation) DestroyMenu(punctuation);
            if (widths) DestroyMenu(widths);
            if (schemes) DestroyMenu(schemes);
            if (menu) DestroyMenu(menu);
            return E_OUTOFMEMORY;
        }
        AppendMenuW(menu, MF_STRING | MF_DISABLED,
                    0, IsAsciiMode() ? L"当前：英文模式" : L"当前：中文模式");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        const std::string schema = ReadConfiguredSchema();
        AppendMenuW(schemes, MF_STRING |
                                 (schema == "flypyShape" ? MF_CHECKED : 0),
                    100, kFlypyShapeDisplayName);
        AppendMenuW(schemes, MF_STRING |
                                 (schema == "flypyPhonetic" ? MF_CHECKED : 0),
                    101, L"小鹤双拼");
        AppendMenuW(schemes, MF_STRING |
                                 (schema == "fullPinyin" ? MF_CHECKED : 0),
                    102, L"全拼");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(schemes),
                    L"输入方案");
        const bool full_width = service_ && service_->full_width_;
        AppendMenuW(widths, MF_STRING | (full_width ? MF_CHECKED : 0),
                    110, L"全角");
        AppendMenuW(widths, MF_STRING | (!full_width ? MF_CHECKED : 0),
                    111, L"半角");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(widths),
                    L"字符宽度");
        const FyPunctuationOptions options =
            service_ ? service_->punctuation_ : FyPunctuationOptions{};
        const bool auto_pair = service_ && service_->auto_pair_punct_;
        AppendMenuW(punctuation, MF_STRING | (options.chinese ? MF_CHECKED : 0),
                    150, L"中文标点");
        AppendMenuW(punctuation, MF_STRING | (!options.chinese ? MF_CHECKED : 0),
                    151, L"英文标点");
        AppendMenuW(punctuation, MF_SEPARATOR, 0, nullptr);
        for (const auto &toggle : kPunctuationToggles) {
            AppendMenuW(punctuation,
                        MF_STRING | (options.*toggle.field ? MF_CHECKED : 0) |
                            (options.chinese ? 0 : MF_GRAYED),
                        toggle.command, toggle.label);
        }
        AppendMenuW(punctuation, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(punctuation,
                    MF_STRING | (auto_pair ? MF_CHECKED : 0) |
                        (options.chinese ? 0 : MF_GRAYED),
                    158, L"成对符号自动补全");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(punctuation),
                    L"标点");
        const bool traditional = service_ && service_->traditional_;
        AppendMenuW(scripts, MF_STRING | (!traditional ? MF_CHECKED : 0),
                    120, L"简体中文");
        AppendMenuW(scripts, MF_STRING | (traditional ? MF_CHECKED : 0),
                    121, L"繁体中文");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(scripts),
                    L"繁简切换");

        const bool light_theme = service_ && service_->light_candidate_theme_;
        const fengyu::CandidateAppearance appearance =
            service_ ? service_->appearance_ : fengyu::CandidateAppearance{};
        AppendMenuW(candidate_menu, MF_STRING | (!light_theme ? MF_CHECKED : 0),
                    130, L"深色");
        AppendMenuW(candidate_menu, MF_STRING | (light_theme ? MF_CHECKED : 0),
                    131, L"浅色");
        AppendMenuW(candidate_menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(candidate_menu,
                    MF_STRING |
                        (appearance.layout == fengyu::CandidateLayoutDirection::Horizontal
                             ? MF_CHECKED
                             : 0),
                    132, L"横排候选");
        AppendMenuW(candidate_menu,
                    MF_STRING |
                        (appearance.layout == fengyu::CandidateLayoutDirection::Vertical
                             ? MF_CHECKED
                             : 0),
                    133, L"竖排候选");
        AppendMenuW(candidate_menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(candidate_menu,
                    MF_STRING |
                        (appearance.density == fengyu::CandidateDensity::Compact
                             ? MF_CHECKED
                             : 0),
                    134, L"紧凑布局");
        AppendMenuW(candidate_menu,
                    MF_STRING |
                        (appearance.density == fengyu::CandidateDensity::Standard
                             ? MF_CHECKED
                             : 0),
                    135, L"标准布局");
        AppendMenuW(candidate_menu,
                    MF_STRING |
                        (appearance.density == fengyu::CandidateDensity::Relaxed
                             ? MF_CHECKED
                             : 0),
                    136, L"宽松布局");
        AppendMenuW(candidate_menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(candidate_menu, MF_STRING, 141, L"外观与字体设置...");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(candidate_menu),
                    L"候选框");

        const bool remember_app = service_ && service_->remember_app_mode_;
        const std::string proc = service_ ? service_->current_process_ : std::string{};
        const std::optional<fengyu::AppInputMode> user_rule =
            service_ ? fengyu::FindUserAppModeRule(service_->app_rules_, proc)
                     : std::nullopt;
        if (!proc.empty()) {
            const std::wstring header =
                L"当前应用：" + fengyu::Utf8ToWideString(proc);
            AppendMenuW(app_mode_menu, MF_STRING | MF_DISABLED, 0,
                        header.c_str());
            AppendMenuW(app_mode_menu, MF_SEPARATOR, 0, nullptr);
        }
        AppendMenuW(app_mode_menu, MF_STRING | (remember_app ? MF_CHECKED : 0),
                    160, L"按应用记忆上次中英状态");
        AppendMenuW(app_mode_menu, MF_SEPARATOR, 0, nullptr);
        const UINT proc_disabled = proc.empty() ? MF_GRAYED : 0;
        AppendMenuW(
            app_mode_menu,
            MF_STRING | proc_disabled |
                (user_rule && *user_rule == fengyu::AppInputMode::Ascii
                     ? MF_CHECKED
                     : 0),
            161, L"当前应用默认英文");
        AppendMenuW(
            app_mode_menu,
            MF_STRING | proc_disabled |
                (user_rule && *user_rule == fengyu::AppInputMode::Chinese
                     ? MF_CHECKED
                     : 0),
            162, L"当前应用默认中文");
        AppendMenuW(
            app_mode_menu,
            MF_STRING | (user_rule.has_value() ? 0 : MF_GRAYED),
            163, L"清除当前应用规则");
        AppendMenuW(app_mode_menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(app_mode_menu, MF_STRING, 164, L"管理应用规则...");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(app_mode_menu),
                    L"应用模式");

        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, 141, L"外观与应用设置...");
        AppendMenuW(menu, MF_STRING, 140, L"管理自定义词组...");
        if (point.x == 0 && point.y == 0) GetCursorPos(&point);
        const UINT command = TrackPopupMenu(
            menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
            point.x, point.y, 0, GetForegroundWindow(), nullptr);
        HRESULT result = S_OK;
        if (command >= 100 && command <= 102) {
            result = OnMenuSelect(command);
        } else if (command == 110 || command == 111) {
            result = service_
                         ? service_->SetFullWidthFromLanguageBar(command == 110)
                         : E_FAIL;
        } else if (command == 150 || command == 151) {
            result = service_
                         ? service_->SetAsciiPunctuationFromLanguageBar(command == 151)
                         : E_FAIL;
        } else if (FindPunctuationToggle(command)) {
            result = service_
                         ? service_->TogglePunctuationFromLanguageBar(command)
                         : E_FAIL;
        } else if (command == 158) {
            result = service_ ? service_->ToggleAutoPairFromLanguageBar() : E_FAIL;
        } else if (command == 120 || command == 121) {
            result = service_
                         ? service_->SetTraditionalFromLanguageBar(command == 121)
                         : E_FAIL;
        } else if (command == 130 || command == 131) {
            result = service_
                         ? service_->SetCandidateThemeFromLanguageBar(command == 131)
                         : E_FAIL;
        } else if (command == 132 || command == 133) {
            result = service_
                         ? service_->SetCandidateLayoutFromLanguageBar(
                               command == 133
                                   ? fengyu::CandidateLayoutDirection::Vertical
                                   : fengyu::CandidateLayoutDirection::Horizontal)
                         : E_FAIL;
        } else if (command >= 134 && command <= 136) {
            const auto density =
                command == 134
                    ? fengyu::CandidateDensity::Compact
                    : (command == 136 ? fengyu::CandidateDensity::Relaxed
                                      : fengyu::CandidateDensity::Standard);
            result = service_
                         ? service_->SetCandidateDensityFromLanguageBar(density)
                         : E_FAIL;
        } else if (command == 160) {
            result = service_
                         ? service_->ToggleRememberAppModeFromLanguageBar()
                         : E_FAIL;
        } else if (command == 161) {
            result = service_
                         ? service_->SetCurrentAppRuleFromLanguageBar(
                               fengyu::AppInputMode::Ascii)
                         : E_FAIL;
        } else if (command == 162) {
            result = service_
                         ? service_->SetCurrentAppRuleFromLanguageBar(
                               fengyu::AppInputMode::Chinese)
                         : E_FAIL;
        } else if (command == 163) {
            result = service_
                         ? service_->SetCurrentAppRuleFromLanguageBar(std::nullopt)
                         : E_FAIL;
        } else if (command == 141 || command == 164) {
            result = service_
                         ? service_->OpenAppearanceSettingsFromLanguageBar()
                         : E_FAIL;
        } else if (command == 140) {
            result = service_
                         ? service_->ManageCustomPhrasesFromLanguageBar()
                         : E_FAIL;
        }
        DestroyMenu(menu);
        return result;
    }
    HRESULT STDMETHODCALLTYPE InitMenu(ITfMenu *menu) override {
        if (!menu) return E_POINTER;
        DebugLog("language-bar-init-menu");
        const std::string schema = ReadConfiguredSchema();
        const auto add = [&](UINT id, const wchar_t *text,
                             const char *value) -> HRESULT {
            DWORD flags = (schema == value) ? TF_LBMENUF_CHECKED : 0;
            return menu->AddMenuItem(id, flags, nullptr, nullptr, text,
                                     static_cast<ULONG>(wcslen(text)), nullptr);
        };
        HRESULT result = add(100, kFlypyShapeDisplayName, "flypyShape");
        if (FAILED(result)) return result;
        result = add(101, L"小鹤双拼", "flypyPhonetic");
        if (FAILED(result)) return result;
        return add(102, L"全拼", "fullPinyin");
    }
    HRESULT STDMETHODCALLTYPE OnMenuSelect(UINT id) override {
        if (id == 110 || id == 111) {
            return service_ ? service_->SetFullWidthFromLanguageBar(id == 110)
                            : E_FAIL;
        }
        if (id == 150 || id == 151) {
            return service_ ? service_->SetAsciiPunctuationFromLanguageBar(id == 151)
                            : E_FAIL;
        }
        if (FindPunctuationToggle(id)) {
            return service_ ? service_->TogglePunctuationFromLanguageBar(id)
                            : E_FAIL;
        }
        if (id == 158) {
            return service_ ? service_->ToggleAutoPairFromLanguageBar() : E_FAIL;
        }
        if (id == 120 || id == 121) {
            return service_ ? service_->SetTraditionalFromLanguageBar(id == 121)
                            : E_FAIL;
        }
        if (id == 130 || id == 131) {
            return service_ ? service_->SetCandidateThemeFromLanguageBar(id == 131)
                            : E_FAIL;
        }
        if (id == 132 || id == 133) {
            return service_
                       ? service_->SetCandidateLayoutFromLanguageBar(
                             id == 133
                                 ? fengyu::CandidateLayoutDirection::Vertical
                                 : fengyu::CandidateLayoutDirection::Horizontal)
                       : E_FAIL;
        }
        if (id >= 134 && id <= 136) {
            const auto density =
                id == 134 ? fengyu::CandidateDensity::Compact
                          : (id == 136 ? fengyu::CandidateDensity::Relaxed
                                       : fengyu::CandidateDensity::Standard);
            return service_ ? service_->SetCandidateDensityFromLanguageBar(density)
                            : E_FAIL;
        }
        if (id == 160) {
            return service_ ? service_->ToggleRememberAppModeFromLanguageBar()
                            : E_FAIL;
        }
        if (id == 161) {
            return service_ ? service_->SetCurrentAppRuleFromLanguageBar(
                                  fengyu::AppInputMode::Ascii)
                            : E_FAIL;
        }
        if (id == 162) {
            return service_ ? service_->SetCurrentAppRuleFromLanguageBar(
                                  fengyu::AppInputMode::Chinese)
                            : E_FAIL;
        }
        if (id == 163) {
            return service_ ? service_->SetCurrentAppRuleFromLanguageBar(
                                  std::nullopt)
                            : E_FAIL;
        }
        if (id == 141 || id == 164) {
            return service_ ? service_->OpenAppearanceSettingsFromLanguageBar()
                            : E_FAIL;
        }
        const char *schema = id == 100 ? "flypyShape"
                             : id == 101 ? "flypyPhonetic"
                                         : id == 102 ? "fullPinyin" : nullptr;
        if (!schema) return S_FALSE;
        const bool saved = WriteConfiguredSchema(schema);
        DebugLog("language-bar-menu-select", saved ? S_OK : E_FAIL,
                 static_cast<WPARAM>(id));
        DebugLog(id == 100 ? "schema-menu-flypy-shape"
                 : id == 101 ? "schema-menu-flypy-phonetic"
                              : "schema-menu-full-pinyin",
                 saved ? S_OK : E_FAIL);
        if (saved && sink_) {
            sink_->OnUpdate(TF_LBI_STATUS | TF_LBI_TEXT |
                            TF_LBI_TOOLTIP | TF_LBI_ICON);
        }
        return saved ? S_OK : E_FAIL;
    }
    HRESULT STDMETHODCALLTYPE GetIcon(HICON *icon) override {
        if (!icon) return E_POINTER;
        // The registered profile owns the windwhisper brand icon. The
        // clickable mode button states its current mode directly.
        *icon = CreateInputModeIcon(IsAsciiMode());
        DebugLog("language-bar-get-icon", *icon ? S_OK : E_FAIL);
        return *icon ? S_OK : E_FAIL;
    }
    HRESULT STDMETHODCALLTYPE GetText(BSTR *text) override {
        if (!text) return E_POINTER;
        *text = SysAllocString(IsAsciiMode() ? L"英" : L"中");
        return *text ? S_OK : E_OUTOFMEMORY;
    }

    void NotifyModeChanged() {
        if (sink_) {
            sink_->OnUpdate(TF_LBI_TEXT | TF_LBI_TOOLTIP | TF_LBI_ICON |
                            TF_LBI_STATUS);
        }
    }

    void Detach() { service_ = nullptr; }

    HRESULT STDMETHODCALLTYPE AdviseSink(
        REFIID riid, IUnknown *unknown, DWORD *cookie) override {
        if (!cookie) return E_POINTER;
        *cookie = TF_INVALID_COOKIE;
        if (riid != IID_ITfLangBarItemSink) {
            return CONNECT_E_CANNOTCONNECT;
        }
        if (!unknown) return E_INVALIDARG;
        if (sink_) return CONNECT_E_ADVISELIMIT;
        const HRESULT result = unknown->QueryInterface(
            IID_ITfLangBarItemSink, reinterpret_cast<void **>(&sink_));
        if (FAILED(result)) {
            sink_ = nullptr;
            return E_NOINTERFACE;
        }
        *cookie = kSinkCookie;
        StartThemeNotifications();
        DebugLog("language-bar-advise-sink");
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE UnadviseSink(DWORD cookie) override {
        if (cookie != kSinkCookie || !sink_) return CONNECT_E_NOCONNECTION;
        StopThemeNotifications();
        sink_->Release();
        sink_ = nullptr;
        DebugLog("language-bar-unadvise-sink");
        return S_OK;
    }

private:
    static LRESULT CALLBACK ThemeWindowProc(HWND window, UINT message,
                                            WPARAM wparam, LPARAM lparam) {
        auto *self = reinterpret_cast<FengYuLanguageBarButton *>(
            GetWindowLongPtrW(window, GWLP_USERDATA));
        if (message == WM_NCCREATE) {
            self = static_cast<FengYuLanguageBarButton *>(
                reinterpret_cast<CREATESTRUCTW *>(lparam)->lpCreateParams);
            SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        }
        if (self && (message == WM_SETTINGCHANGE || message == WM_THEMECHANGED ||
                     message == WM_SYSCOLORCHANGE)) {
            // Queue the refresh after the shell's broadcast has completed.
            PostMessageW(window, WM_APP + 1, 0, 0);
            return 0;
        }
        if (self && message == WM_APP + 1) {
            const COLORREF color = fengyu::ReadInputModeIconColor();
            if (color != self->icon_color_) {
                self->icon_color_ = color;
                ITfLangBarItemSink *sink = self->sink_;
                if (sink) {
                    sink->AddRef();
                    sink->OnUpdate(TF_LBI_ICON);
                    sink->Release();
                }
            }
            return 0;
        }
        if (message == WM_NCDESTROY) SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        return DefWindowProcW(window, message, wparam, lparam);
    }

    void StartThemeNotifications() {
        if (theme_window_) return;
        icon_color_ = fengyu::ReadInputModeIconColor();
        HMODULE module = nullptr;
        if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                  GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                               reinterpret_cast<LPCWSTR>(&ThemeWindowProc), &module)) return;
        WNDCLASSW window_class{};
        window_class.hInstance = module;
        window_class.lpfnWndProc = ThemeWindowProc;
        window_class.lpszClassName = kThemeWindowClass;
        if (!RegisterClassW(&window_class) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return;
        theme_module_ = module;
        // A hidden top-level window receives theme broadcasts; HWND_MESSAGE
        // does not. There is no timer or work added to the key event path.
        theme_window_ = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
            kThemeWindowClass, L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, module, this);
    }

    void StopThemeNotifications() {
        if (theme_window_) DestroyWindow(theme_window_);
        theme_window_ = nullptr;
        // Other active instances keep the class registered until the last
        // theme window is destroyed.
        if (theme_module_) UnregisterClassW(kThemeWindowClass, theme_module_);
        theme_module_ = nullptr;
    }

    static constexpr wchar_t kThemeWindowClass[] = L"WindWhisperInputModeTheme";
    HWND theme_window_ = nullptr;
    HMODULE theme_module_ = nullptr;
    COLORREF icon_color_ = CLR_INVALID;
    bool IsAsciiMode() const {
        return service_ && service_->ascii_mode_;
    }
    static constexpr DWORD kSinkCookie = 1;
    LONG refs_ = 1;
    ITfLangBarItemSink *sink_ = nullptr;
    FengYuTextService *service_ = nullptr;
};

namespace {
HRESULT GetSelectionRange(
    ITfContext *context, TfEditCookie cookie, ITfRange **range) {
    if (!range) {
        return E_POINTER;
    }
    *range = nullptr;
    TF_SELECTION selection{};
    ULONG fetched = 0;
    const HRESULT result = context->GetSelection(
        cookie, TF_DEFAULT_SELECTION, 1, &selection, &fetched);
    if (FAILED(result)) {
        return result;
    }
    if (fetched != 1 || !selection.range) {
        return E_FAIL;
    }
    *range = selection.range;
    return S_OK;
}

HRESULT CollapseAndMoveCaret(
    ITfContext *context, ITfRange *range, TfEditCookie cookie,
    size_t text_utf16_len, size_t cursor_back) {
    const HRESULT collapse_result = range->Collapse(cookie, TF_ANCHOR_END);
    if (FAILED(collapse_result)) {
        DebugLog("range-collapse", collapse_result);
        return collapse_result;
    }
    if (cursor_back > 0) {
        const size_t rewind = (std::min)(cursor_back, text_utf16_len);
        if (rewind > 0 && rewind <= static_cast<size_t>(LONG_MAX)) {
            LONG shifted = 0;
            const HRESULT shift_result = range->ShiftStart(
                cookie, -static_cast<LONG>(rewind), &shifted, nullptr);
            if (SUCCEEDED(shift_result) && shifted < 0) {
                const HRESULT start_collapse =
                    range->Collapse(cookie, TF_ANCHOR_START);
                if (FAILED(start_collapse)) {
                    DebugLog("range-rewind-collapse", start_collapse);
                    range->Collapse(cookie, TF_ANCHOR_END);
                }
            } else {
                DebugLog("range-rewind-shift", shift_result,
                         static_cast<WPARAM>(rewind));
                range->Collapse(cookie, TF_ANCHOR_END);
            }
        }
    }
    TF_SELECTION selection{};
    selection.range = range;
    selection.style.ase = TF_AE_NONE;
    selection.style.fInterimChar = FALSE;
    const HRESULT selection_result = context->SetSelection(cookie, 1, &selection);
    DebugLog("context-set-selection", selection_result);
    return selection_result;
}

HRESULT ReplaceRangeAndMoveCaret(
    ITfContext *context, ITfRange *range, TfEditCookie cookie,
    const std::wstring &text, size_t cursor_back = 0) {
    if (text.size() > static_cast<size_t>(LONG_MAX)) {
        return E_INVALIDARG;
    }
    const HRESULT set_result = range->SetText(
        cookie, 0, text.empty() ? nullptr : text.data(),
        static_cast<LONG>(text.size()));
    if (FAILED(set_result)) {
        DebugLog("range-set-text", set_result,
                 static_cast<WPARAM>(text.size()));
        return set_result;
    }
    return CollapseAndMoveCaret(context, range, cookie, text.size(), cursor_back);
}

void ShowCandidates(CandidateWindow &, ITfContext *, TfEditCookie,
                    ITfComposition *, const fy_snapshot &);

class FengYuCompositionSink final : public ITfCompositionSink {
public:
    FengYuCompositionSink() { InterlockedIncrement(&g_object_count); }
    ~FengYuCompositionSink() { InterlockedDecrement(&g_object_count); }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) {
            return E_POINTER;
        }
        *object = nullptr;
        if (riid != IID_IUnknown && riid != IID_ITfCompositionSink) {
            return E_NOINTERFACE;
        }
        *object = static_cast<ITfCompositionSink *>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&refs_);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = InterlockedDecrement(&refs_);
        if (refs == 0) {
            delete this;
        }
        return refs;
    }

    HRESULT STDMETHODCALLTYPE OnCompositionTerminated(TfEditCookie, ITfComposition *) override {
        DebugLog("composition-terminated");
        return S_OK;
    }

private:
    LONG refs_ = 1;
};

class FengYuEditSession final : public ITfEditSession {
public:
    FengYuEditSession(std::shared_ptr<FengYuContextSession> state,
                      std::wstring composition, std::wstring commit,
                      size_t commit_cursor_back = 0)
        : state_(std::move(state)), composition_(std::move(composition)),
          commit_(std::move(commit)),
          commit_cursor_back_(commit_cursor_back) {
        InterlockedIncrement(&g_object_count);
    }

    ~FengYuEditSession() {
        InterlockedDecrement(&g_object_count);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) {
            return E_POINTER;
        }
        *object = nullptr;
        if (riid != IID_IUnknown && riid != IID_ITfEditSession) {
            return E_NOINTERFACE;
        }
        *object = static_cast<ITfEditSession *>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&refs_);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = InterlockedDecrement(&refs_);
        if (refs == 0) {
            delete this;
        }
        return refs;
    }

    HRESULT STDMETHODCALLTYPE DoEditSession(TfEditCookie cookie) override {
        HRESULT result = S_OK;
        if (!commit_.empty()) {
            result = Commit(cookie);
        } else if (!composition_.empty()) {
            result = UpdateComposition(cookie);
            if (SUCCEEDED(result)) {
                fy_snapshot snapshot{};
                if (fy_session_snapshot(state_->session, &snapshot)) {
                    ShowCandidates(*state_->candidate_window, state_->context,
                                   cookie, state_->composition, snapshot);
                }
            }
        } else {
            result = CancelComposition(cookie);
        }
        if (!commit_.empty() || composition_.empty()) {
            if (state_->candidate_window) {
                state_->candidate_window->Hide();
            }
        }
        DebugLog("do-edit-session", result,
                 static_cast<WPARAM>(composition_.size()),
                 !commit_.empty());
        if (FAILED(result)) {
            fy_session_reset(state_->session);
        }
        return result;
    }

private:
    HRESULT StartComposition(TfEditCookie cookie, const std::wstring &initial_text) {
        ITfContextComposition *manager = nullptr;
        HRESULT result = state_->context->QueryInterface(
            IID_ITfContextComposition,
            reinterpret_cast<void **>(&manager));
        if (FAILED(result)) {
            DebugLog("composition-context-interface", result);
            return result;
        }

        ITfInsertAtSelection *inserter = nullptr;
        result = state_->context->QueryInterface(
            IID_ITfInsertAtSelection, reinterpret_cast<void **>(&inserter));
        if (SUCCEEDED(result)) {
            ITfRange *inserted_range = nullptr;
            result = inserter->InsertTextAtSelection(
                cookie, TF_IAS_QUERYONLY, nullptr, 0, &inserted_range);
            DebugLog("insert-initial-composition-text", result,
                     static_cast<WPARAM>(initial_text.size()));
            inserter->Release();
            if (SUCCEEDED(result) && inserted_range) {
                auto *sink = new FengYuCompositionSink();
                result = manager->StartComposition(
                    cookie, inserted_range, sink, &state_->composition);
                DebugLog("start-composition", result);
                sink->Release();
                inserted_range->Release();
            } else if (SUCCEEDED(result)) {
                result = E_FAIL;
            }
        }
        manager->Release();
        return result;
    }

    HRESULT UpdateComposition(TfEditCookie cookie) {
        if (!state_->composition) {
            const HRESULT start_result = StartComposition(cookie, composition_);
            if (FAILED(start_result)) {
                return start_result;
            }
        }
        ITfRange *range = nullptr;
        const HRESULT range_result = state_->composition->GetRange(&range);
        if (FAILED(range_result)) {
            DebugLog("composition-get-range", range_result);
            return range_result;
        }
        const HRESULT result = ReplaceRangeAndMoveCaret(
            state_->context, range, cookie, composition_);
        DebugLog("update-composition", result,
                 static_cast<WPARAM>(composition_.size()));
        range->Release();
        return result;
    }

    HRESULT Commit(TfEditCookie cookie) {
        if (commit_.size() > static_cast<size_t>(LONG_MAX)) {
            return E_INVALIDARG;
        }
        ITfRange *range = nullptr;
        HRESULT result = state_->composition
                             ? state_->composition->GetRange(&range)
                             : GetSelectionRange(state_->context, cookie, &range);
        if (SUCCEEDED(result) && range) {
            result = range->SetText(cookie, 0,
                                    commit_.empty() ? nullptr : commit_.data(),
                                    static_cast<LONG>(commit_.size()));
            if (FAILED(result)) {
                DebugLog("range-set-text", result,
                         static_cast<WPARAM>(commit_.size()));
            }
        }
        if (state_->composition) {
            const HRESULT end_result = state_->composition->EndComposition(cookie);
            state_->composition->Release();
            state_->composition = nullptr;
            if (SUCCEEDED(result)) {
                result = end_result;
            }
        }
        if (SUCCEEDED(result) && range) {
            result = CollapseAndMoveCaret(state_->context, range, cookie,
                                          commit_.size(), commit_cursor_back_);
        }
        if (range) {
            range->Release();
        }
        return result;
    }

    HRESULT CancelComposition(TfEditCookie cookie) {
        if (!state_->composition) {
            return S_OK;
        }
        ITfRange *range = nullptr;
        HRESULT result = state_->composition->GetRange(&range);
        if (SUCCEEDED(result)) {
            result = ReplaceRangeAndMoveCaret(state_->context, range, cookie, L"");
        }
        if (range) {
            range->Release();
        }
        const HRESULT end_result = state_->composition->EndComposition(cookie);
        state_->composition->Release();
        state_->composition = nullptr;
        return FAILED(result) ? result : end_result;
    }

    LONG refs_ = 1;
    std::shared_ptr<FengYuContextSession> state_;
    std::wstring composition_;
    std::wstring commit_;
    size_t commit_cursor_back_ = 0;
};

bool QueueEditSession(
    const std::shared_ptr<FengYuContextSession> &state, TfClientId client_id,
    const std::wstring &composition, const std::wstring &commit,
    size_t commit_cursor_back = 0) {
    if (!state || client_id == TF_CLIENTID_NULL) {
        return false;
    }
    auto *edit_session = new FengYuEditSession(state, composition, commit,
                                               commit_cursor_back);
    HRESULT session_result = E_FAIL;
    HRESULT request_result = state->context->RequestEditSession(
        client_id, edit_session, TF_ES_SYNC | TF_ES_READWRITE, &session_result);
    if (request_result == TF_E_SYNCHRONOUS || request_result == TF_E_LOCKED ||
        (SUCCEEDED(request_result) &&
         (session_result == TF_E_SYNCHRONOUS || session_result == TF_E_LOCKED))) {
        request_result = state->context->RequestEditSession(
            client_id, edit_session, TF_ES_ASYNC | TF_ES_READWRITE, &session_result);
    }
    edit_session->Release();
    DebugLog("request-edit-session", request_result,
             static_cast<WPARAM>(session_result),
             SUCCEEDED(request_result) && SUCCEEDED(session_result));
    return SUCCEEDED(request_result) && SUCCEEDED(session_result);
}
}

FengYuTextService::FengYuTextService()
    : current_process_(fengyu::CurrentProcessExecutableName()),
      state_(std::make_unique<FengYuTextServiceState>()) {
    InterlockedIncrement(&g_object_count);
    state_->SetCandidateCallbacks(
        [this](size_t index) { SelectCandidateFromWindow(index); },
        [this](int delta) { PageCandidatesFromWindow(delta); });
}

namespace {
void ShowCandidates(
    CandidateWindow &window, ITfContext *context, TfEditCookie cookie,
    ITfComposition *composition, const fy_snapshot &snapshot) {
    if (!context || !snapshot.is_composing || snapshot.candidate_count == 0) {
        DebugLog("candidate-hidden-no-data", S_OK,
                 static_cast<WPARAM>(snapshot.candidate_count));
        window.Hide();
        return;
    }
    ITfRange *range = nullptr;
    HRESULT result = composition ? composition->GetRange(&range)
                                 : GetSelectionRange(context, cookie, &range);
    if (FAILED(result) || !range) {
        DebugLog("candidate-get-range", result);
        window.Hide();
        return;
    }
    ITfContextView *view = nullptr;
    result = context->GetActiveView(&view);
    RECT bounds{};
    HWND owner = nullptr;
    BOOL clipped = FALSE;
    if (SUCCEEDED(result)) {
        if (FAILED(view->GetWnd(&owner)) || !owner) owner = GetFocus();
        result = view->GetTextExt(cookie, range, &bounds, &clipped);
        if (FAILED(result) || bounds.bottom <= bounds.top) {
            DebugLog("candidate-text-layout-unavailable", result);
            // Modern text hosts can defer layout until after this edit lock.
            // Anchor to the document view until precise text bounds exist.
            result = view->GetScreenExt(&bounds);
        }
    }
    if (view) {
        view->Release();
    }
    range->Release();
    if (FAILED(result) || bounds.bottom <= bounds.top) {
        DebugLog("candidate-get-text-ext", result);
        window.Hide();
        return;
    }
    std::vector<CandidateWindowItem> items;
    items.reserve(snapshot.candidate_count);
    for (size_t index = 0; index < snapshot.candidate_count; ++index) {
        const fy_candidate &candidate = snapshot.candidates[index];
        items.push_back({Utf8ToWide(candidate.text, candidate.text_len),
                         Utf8ToWide(candidate.comment, candidate.comment_len)});
    }
    POINT point{bounds.left, bounds.bottom};
    if (!owner) owner = GetFocus();
    if (!window.Create(GetModuleHandleW(nullptr), owner)) {
        DebugLog("candidate-create-failed", HRESULT_FROM_WIN32(window.last_error()));
        return;
    }
    const UINT dpi = owner ? GetDpiForWindow(owner) : 96;
    window.ShowAt(point, dpi, items, snapshot.highlighted, snapshot.page,
                  snapshot.page_count);
    DebugLog("candidate-show", HRESULT_FROM_WIN32(window.last_error()),
             static_cast<WPARAM>(snapshot.candidate_count));
}
}

FengYuTextService::~FengYuTextService() {
    if (state_) {
        state_->SetCandidateCallbacks({}, {});
    }
    Deactivate();
    InterlockedDecrement(&g_object_count);
}

HRESULT FengYuTextService::QueryInterface(REFIID riid, void **object) {
    if (!object) {
        return E_POINTER;
    }
    *object = nullptr;
    if (riid == IID_IUnknown || riid == IID_ITfTextInputProcessor ||
        riid == IID_ITfTextInputProcessorEx) {
        *object = static_cast<ITfTextInputProcessorEx *>(this);
    } else if (riid == IID_ITfKeyEventSink) {
        *object = static_cast<ITfKeyEventSink *>(this);
    } else if (riid == IID_ITfThreadMgrEventSink) {
        *object = static_cast<ITfThreadMgrEventSink *>(this);
    } else if (riid == IID_ITfFunctionProvider) {
        *object = static_cast<ITfFunctionProvider *>(this);
    } else {
        return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
}

ULONG FengYuTextService::AddRef() {
    return InterlockedIncrement(&refs_);
}

ULONG FengYuTextService::Release() {
    const ULONG refs = InterlockedDecrement(&refs_);
    if (refs == 0) {
        delete this;
    }
    return refs;
}

HRESULT FengYuTextService::Activate(ITfThreadMgr *thread_manager, TfClientId client_id) {
    return ActivateEx(thread_manager, client_id, 0);
}

HRESULT FengYuTextService::ActivateEx(
    ITfThreadMgr *thread_manager, TfClientId client_id, DWORD) {
    if (!thread_manager || client_id == TF_CLIENTID_NULL) {
        return E_INVALIDARG;
    }

    DebugLog("activate-begin");
    Deactivate();
    thread_manager_ = thread_manager;
    thread_manager_->AddRef();
    client_id_ = client_id;

    HRESULT result = thread_manager_->QueryInterface(
        IID_ITfSource, reinterpret_cast<void **>(&thread_source_));
    if (SUCCEEDED(result)) {
        result = thread_source_->AdviseSink(
            IID_ITfThreadMgrEventSink,
            static_cast<ITfThreadMgrEventSink *>(this),
            &thread_event_sink_cookie_);
    }
    if (SUCCEEDED(result)) {
        result = thread_manager_->QueryInterface(
            IID_ITfKeystrokeMgr, reinterpret_cast<void **>(&keystroke_manager_));
    }
    // Register the language-bar configuration button independently of the
    // key-sink handshake.  Some hosts reject AdviseKeyEventSink until a text
    // context is focused, but the language-bar item must still be discoverable
    // while the profile is selected.
    if (SUCCEEDED(result)) {
        RegisterLanguageBarItem();
    }
    if (SUCCEEDED(result)) {
        result = keystroke_manager_->AdviseKeyEventSink(
            client_id_, static_cast<ITfKeyEventSink *>(this), TRUE);
        key_sink_advised_ = SUCCEEDED(result);
    }
    if (SUCCEEDED(result)) {
        ReloadAllSettings(true);
        DebugLog("schema-loaded");
    }
    if (FAILED(result)) {
        Deactivate();
    }
    DebugLog("activate-result", result, key_sink_advised_ ? 1 : 0);
    return result;
}

HRESULT FengYuTextService::Deactivate() {
    DebugLog("deactivate-begin");
    if (thread_source_) {
        if (thread_event_sink_cookie_ != TF_INVALID_COOKIE) {
            thread_source_->UnadviseSink(thread_event_sink_cookie_);
            thread_event_sink_cookie_ = TF_INVALID_COOKIE;
        }
        thread_source_->Release();
        thread_source_ = nullptr;
    }
    if (keystroke_manager_) {
        if (key_sink_advised_ && client_id_ != TF_CLIENTID_NULL) {
            keystroke_manager_->UnadviseKeyEventSink(client_id_);
        }
        key_sink_advised_ = false;
        keystroke_manager_->Release();
        keystroke_manager_ = nullptr;
    }

    UnregisterLanguageBarItem();

    for (const auto &context : state_->Drain()) {
        QueueEditSession(context, client_id_, L"", L"");
    }
    if (thread_manager_) {
        thread_manager_->Release();
        thread_manager_ = nullptr;
    }
    client_id_ = TF_CLIENTID_NULL;
    ascii_mode_ = false;
    had_focus_ = false;
    app_mode_applied_ = false;
    shift_tap_.Reset();
    DebugLog("deactivate-result");
    return S_OK;
}

bool FengYuTextService::MapKey(
    ITfContext *context, WPARAM virtual_key, uint32_t *key,
    uint32_t *modifiers) const {
    if (!context || !key || !modifiers || client_id_ == TF_CLIENTID_NULL ||
        ascii_mode_) {
        return false;
    }
    const bool control = KeyStateDown(VK_CONTROL);
    const bool alt = KeyStateDown(VK_MENU);
    const bool system_shortcut = virtual_key == VK_LWIN || virtual_key == VK_RWIN ||
                                 KeyStateDown(VK_LWIN) || KeyStateDown(VK_RWIN);
    // System shortcuts must never enter COM context probing or engine state.
    // This keeps Win+R/Win+E/Ctrl+Esc on the operating system's fast path.
    if (control || alt || system_shortcut) {
        return false;
    }
    ITfContextComposition *composition_manager = nullptr;
    if (FAILED(context->QueryInterface(
            IID_ITfContextComposition,
            reinterpret_cast<void **>(&composition_manager)))) {
        return false;
    }
    composition_manager->Release();

    bool composing = false;
    if (const auto session = state_->Find(context)) {
        fy_snapshot snapshot{};
        composing = fy_session_snapshot(session->session, &snapshot) &&
                    snapshot.is_composing;
    }
    FyMappedKey mapped{};
    if (!FyMapVirtualKey(
            virtual_key, KeyStateDown(VK_SHIFT),
            (GetKeyState(VK_CAPITAL) & 1) != 0, control, alt, composing,
            full_width_, punctuation_, &mapped, system_shortcut)) {
        return false;
    }
    *key = mapped.key;
    *modifiers = mapped.modifiers;
    return true;
}

HRESULT FengYuTextService::OnTestKeyDown(
    ITfContext *context, WPARAM virtual_key, LPARAM, BOOL *eaten) {
    if (!eaten) {
        return E_POINTER;
    }
    if (shift_tap_.TestKeyDown(virtual_key)) {
        *eaten = TRUE;
        DebugLog("test-shift-down", S_OK, virtual_key, *eaten);
        return S_OK;
    }
    uint32_t key = 0;
    uint32_t modifiers = 0;
    *eaten = MapKey(context, virtual_key, &key, &modifiers) ? TRUE : FALSE;
    if (!*eaten && !ascii_mode_) NoteHostKey(context, virtual_key);
    DebugLog("test-key-down", S_OK, virtual_key, *eaten);
    return S_OK;
}

void FengYuTextService::NoteHostKey(ITfContext *context, WPARAM virtual_key) {
    // Keys passed to the host never reach the engine; tell it what the host
    // typed so "3.14" and "12:30" keep half-width '.' and ':'. Ignore pure
    // modifier keys so pressing Shift before ':' never clears a preceding digit.
    if (!context) return;
    switch (virtual_key) {
    case VK_SHIFT:
    case VK_LSHIFT:
    case VK_RSHIFT:
    case VK_CONTROL:
    case VK_LCONTROL:
    case VK_RCONTROL:
    case VK_MENU:
    case VK_LMENU:
    case VK_RMENU:
    case VK_LWIN:
    case VK_RWIN:
    case VK_CAPITAL:
    case VK_NUMLOCK:
    case VK_SCROLL:
        return;
    default:
        break;
    }
    if (KeyStateDown(VK_CONTROL) || KeyStateDown(VK_MENU) ||
        KeyStateDown(VK_LWIN) || KeyStateDown(VK_RWIN)) {
        state_->NoteHostChar(context, '\0');
        return;
    }
    const bool shift = KeyStateDown(VK_SHIFT);
    char character = static_cast<char>(FyPrintableCharacter(virtual_key, shift));
    if (character == 0 && virtual_key >= VK_NUMPAD0 &&
        virtual_key <= VK_NUMPAD9 && !shift &&
        (GetKeyState(VK_NUMLOCK) & 1) != 0) {
        character = static_cast<char>('0' + (virtual_key - VK_NUMPAD0));
    } else if (character == 0 && virtual_key >= 'A' && virtual_key <= 'Z') {
        character = static_cast<char>(shift ? virtual_key
                                            : (virtual_key - 'A' + 'a'));
    }
    state_->NoteHostChar(context, character);
}

HRESULT FengYuTextService::OnTestKeyUp(
    ITfContext *, WPARAM virtual_key, LPARAM, BOOL *eaten) {
    if (!eaten) {
        return E_POINTER;
    }
    *eaten = shift_tap_.TestKeyUp(virtual_key) ? TRUE : FALSE;
    DebugLog("test-key-up", S_OK, virtual_key, *eaten);
    return S_OK;
}

HRESULT FengYuTextService::OnKeyDown(
    ITfContext *context, WPARAM virtual_key, LPARAM flags, BOOL *eaten) {
    if (!eaten) {
        return E_POINTER;
    }
    *eaten = FALSE;
    // Observe direct deliveries too, before shortcut mapping returns early.
    if (!FyShiftTapState::IsShiftKey(virtual_key)) {
        shift_tap_.KeyDown(virtual_key, false, false);
    }
    if (FyShiftTapState::IsShiftKey(virtual_key)) {
        const bool repeat =
            (static_cast<ULONG_PTR>(flags) & (1ull << 30)) != 0;
        shift_tap_.KeyDown(
            virtual_key, repeat,
            KeyStateDown(VK_CONTROL) || KeyStateDown(VK_MENU) ||
                KeyStateDown(VK_LWIN) || KeyStateDown(VK_RWIN));
        *eaten = TRUE;
        DebugLog("shift-down", S_OK, virtual_key, *eaten);
        return S_OK;
    }
    uint32_t key = 0;
    uint32_t modifiers = 0;
    if (!MapKey(context, virtual_key, &key, &modifiers)) {
        if (!ascii_mode_) NoteHostKey(context, virtual_key);
        DebugLog("key-down-unmapped", S_OK, virtual_key, FALSE);
        return S_OK;
    }

    const auto session = state_->GetOrCreate(context);
    if (!session || !fy_session_process_key(session->session, key, modifiers)) {
        DebugLog("key-down-engine-rejected", S_OK, virtual_key, FALSE);
        return S_OK;
    }
    if (!ApplySnapshotToContext(context, session)) {
        return S_OK;
    }
    *eaten = TRUE;
    DebugLog("key-down-eaten", S_OK, virtual_key, TRUE);
    return S_OK;
}

bool FengYuTextService::ApplySnapshotToContext(
    ITfContext *context, const std::shared_ptr<FengYuContextSession> &session) {
    if (!context || !session) return false;
    fy_snapshot snapshot{};
    if (!fy_session_snapshot(session->session, &snapshot)) {
        fy_session_reset(session->session);
        state_->Remove(context);
        return false;
    }
    const std::wstring composition =
        Utf8ToWide(snapshot.composition, snapshot.composition_len);
    const std::wstring commit = Utf8ToWide(snapshot.commit, snapshot.commit_len);
    DebugLog("snapshot", S_OK, static_cast<WPARAM>(composition.size()),
             !commit.empty());
    if (!QueueEditSession(session, client_id_, composition, commit,
                          snapshot.commit_cursor_back)) {
        fy_session_reset(session->session);
        state_->Remove(context);
        return false;
    }
    return true;
}

void FengYuTextService::SelectCandidateFromWindow(size_t index) {
    if (client_id_ == TF_CLIENTID_NULL || !thread_manager_) return;
    ITfDocumentMgr *document_manager = nullptr;
    ITfContext *context = nullptr;
    if (SUCCEEDED(thread_manager_->GetFocus(&document_manager)) &&
        document_manager) {
        document_manager->GetTop(&context);
        document_manager->Release();
    }
    if (!context) return;
    if (const auto session = state_->Find(context)) {
        if (fy_session_select_candidate(session->session, index)) {
            ApplySnapshotToContext(context, session);
        }
    }
    context->Release();
}

void FengYuTextService::PageCandidatesFromWindow(int delta) {
    if (client_id_ == TF_CLIENTID_NULL || !thread_manager_) return;
    ITfDocumentMgr *document_manager = nullptr;
    ITfContext *context = nullptr;
    if (SUCCEEDED(thread_manager_->GetFocus(&document_manager)) &&
        document_manager) {
        document_manager->GetTop(&context);
        document_manager->Release();
    }
    if (!context) return;
    if (const auto session = state_->Find(context)) {
        if (fy_session_page(session->session, delta)) {
            ApplySnapshotToContext(context, session);
        }
    }
    context->Release();
}

HRESULT FengYuTextService::OnKeyUp(
    ITfContext *context, WPARAM key, LPARAM, BOOL *eaten) {
    if (!eaten) {
        return E_POINTER;
    }
    *eaten = FALSE;
    if (KeyStateDown(VK_CONTROL) || KeyStateDown(VK_MENU) ||
        KeyStateDown(VK_LWIN) || KeyStateDown(VK_RWIN)) {
        shift_tap_.Reset();
    }
    if (!shift_tap_.KeyUp(key)) {
        return S_OK;
    }
    const HRESULT result = ToggleInputMode(context);
    *eaten = SUCCEEDED(result) ? TRUE : FALSE;
    DebugLog(ascii_mode_ ? "shift-mode-english" : "shift-mode-chinese",
             result, key, *eaten);
    return result;
}

HRESULT FengYuTextService::ToggleInputMode(ITfContext *context) {
    if (client_id_ == TF_CLIENTID_NULL) return E_UNEXPECTED;
    if (context) {
        const auto session = state_->GetOrCreate(context);
        if (!session) return E_OUTOFMEMORY;
        fy_snapshot snapshot{};
        std::wstring literal;
        if (fy_session_snapshot(session->session, &snapshot)) {
            literal = Utf8ToWide(snapshot.composition, snapshot.composition_len);
        }
        fy_session_reset(session->session);
        if (!QueueEditSession(session, client_id_, L"", literal)) {
            state_->Remove(context);
            return E_FAIL;
        }
    }
    ascii_mode_ = !ascii_mode_;
    remember_app_mode_ = fengyu::RememberAppMode();
    if (remember_app_mode_ && !current_process_.empty()) {
        fengyu::WriteRememberedAppMode(
            current_process_, ascii_mode_ ? fengyu::AppInputMode::Ascii
                                          : fengyu::AppInputMode::Chinese);
    }
    if (language_bar_button_) language_bar_button_->NotifyModeChanged();
    DebugLog(ascii_mode_ ? "input-mode-english" : "input-mode-chinese");
    return S_OK;
}

HRESULT FengYuTextService::ToggleInputModeFromLanguageBar() {
    ITfDocumentMgr *document_manager = nullptr;
    ITfContext *context = nullptr;
    if (thread_manager_ &&
        SUCCEEDED(thread_manager_->GetFocus(&document_manager)) &&
        document_manager) {
        document_manager->GetTop(&context);
        document_manager->Release();
    }
    const HRESULT result = ToggleInputMode(context);
    if (context) context->Release();
    DebugLog("language-bar-toggle-mode", result, ascii_mode_ ? 1 : 0);
    return result;
}

HRESULT FengYuTextService::SetFullWidthFromLanguageBar(bool enabled) {
    full_width_ = enabled;
    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    const bool saved = WriteConfiguredBool(kFullWidthValue, enabled);
    if (language_bar_button_) language_bar_button_->NotifyModeChanged();
    DebugLog(enabled ? "character-width-full" : "character-width-half",
             saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::TogglePunctuationFromLanguageBar(UINT command) {
    const PunctuationToggle *toggle = FindPunctuationToggle(command);
    if (!toggle) return E_INVALIDARG;
    bool &enabled = punctuation_.*toggle->field;
    enabled = !enabled;
    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    const bool saved = WriteConfiguredBool(toggle->value, enabled);
    DebugLog("punctuation-key-toggle", saved ? S_OK : E_FAIL,
             static_cast<WPARAM>(command), enabled);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::ToggleAutoPairFromLanguageBar() {
    auto_pair_punct_ = !auto_pair_punct_;
    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    const bool saved = fengyu::SetAutoPairPunctuation(auto_pair_punct_);
    DebugLog("auto-pair-punct-toggle", saved ? S_OK : E_FAIL, 0,
             auto_pair_punct_ ? TRUE : FALSE);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetAsciiPunctuationFromLanguageBar(bool enabled) {
    punctuation_.chinese = !enabled;
    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    const bool saved = WriteConfiguredBool(kAsciiPunctuationValue, enabled);
    if (language_bar_button_) language_bar_button_->NotifyModeChanged();
    DebugLog(enabled ? "punctuation-ascii" : "punctuation-chinese",
             saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetTraditionalFromLanguageBar(bool enabled) {
    traditional_ = enabled;
    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    const bool saved = WriteConfiguredBool(kTraditionalValue, enabled);
    if (language_bar_button_) language_bar_button_->NotifyModeChanged();
    DebugLog(enabled ? "script-traditional" : "script-simplified",
             saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetCandidateThemeFromLanguageBar(bool light) {
    light_candidate_theme_ = light;
    state_->SetCandidateTheme(light_candidate_theme_);
    const bool saved = WriteConfiguredBool(kCandidateLightThemeValue, light);
    DebugLog(light ? "candidate-theme-light" : "candidate-theme-dark",
             saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetCandidateLayoutFromLanguageBar(
    fengyu::CandidateLayoutDirection layout) {
    appearance_.layout = layout;
    state_->SetCandidateAppearance(appearance_);
    const bool saved = fengyu::SetCandidateLayout(layout);
    DebugLog(layout == fengyu::CandidateLayoutDirection::Vertical
                 ? "candidate-layout-vertical"
                 : "candidate-layout-horizontal",
             saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetCandidateDensityFromLanguageBar(
    fengyu::CandidateDensity density) {
    appearance_.density = density;
    state_->SetCandidateAppearance(appearance_);
    const bool saved = fengyu::SetCandidateDensity(density);
    DebugLog("candidate-density", saved ? S_OK : E_FAIL,
             static_cast<WPARAM>(density));
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::ToggleRememberAppModeFromLanguageBar() {
    remember_app_mode_ = !remember_app_mode_;
    const bool saved = fengyu::SetRememberAppMode(remember_app_mode_);
    if (remember_app_mode_ && !current_process_.empty()) {
        fengyu::WriteRememberedAppMode(
            current_process_, ascii_mode_ ? fengyu::AppInputMode::Ascii
                                          : fengyu::AppInputMode::Chinese);
    }
    DebugLog("remember-app-mode-toggle", saved ? S_OK : E_FAIL, 0,
             remember_app_mode_ ? TRUE : FALSE);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::SetCurrentAppRuleFromLanguageBar(
    std::optional<fengyu::AppInputMode> mode) {
    if (current_process_.empty()) return S_FALSE;
    ReloadAppRulesIfChanged(true);
    if (mode.has_value()) {
        fengyu::SetUserAppModeRule(&app_rules_, current_process_, *mode);
    } else {
        fengyu::RemoveUserAppModeRule(&app_rules_, current_process_);
    }
    const auto path = fengyu::AppRulesFilePath();
    const bool saved =
        !path.empty() && fengyu::SaveAppModeRulesFile(path, app_rules_);
    ReloadAppRulesIfChanged(true);
    if (mode.has_value()) {
        const bool target_ascii = (*mode == fengyu::AppInputMode::Ascii);
        if (ascii_mode_ != target_ascii) {
            ascii_mode_ = target_ascii;
            if (language_bar_button_) language_bar_button_->NotifyModeChanged();
        }
        if (remember_app_mode_) {
            fengyu::WriteRememberedAppMode(current_process_, *mode);
        }
    } else {
        fengyu::ClearRememberedAppMode(current_process_);
        ApplyResolvedAppMode(true);
    }
    DebugLog("app-rule-update", saved ? S_OK : E_FAIL);
    return saved ? S_OK : E_FAIL;
}

HRESULT FengYuTextService::OpenAppearanceSettingsFromLanguageBar() {
    const auto result = fengyu::ShowAppearanceSettingsDialog(
        GetForegroundWindow(), current_process_);
    if (result != fengyu::AppearanceSettingsResult::Saved) return S_FALSE;
    ReloadAllSettings(false);
    ApplyResolvedAppMode(true);
    return S_OK;
}

void FengYuTextService::ReloadAppRulesIfChanged(bool force) {
    std::error_code fs_error;
    const auto path = fengyu::AppRulesFilePath();
    std::optional<std::filesystem::file_time_type> current_ts;
    if (!path.empty() && std::filesystem::exists(path, fs_error) && !fs_error) {
        const auto ts = std::filesystem::last_write_time(path, fs_error);
        if (!fs_error) current_ts = ts;
    }
    if (!force && current_ts == app_rules_timestamp_) return;
    app_rules_timestamp_ = current_ts;
    fengyu::AppModeRuleDocument loaded;
    if (!path.empty() && fengyu::LoadAppModeRulesFile(path, &loaded)) {
        app_rules_ = std::move(loaded);
    } else if (path.empty() || !current_ts.has_value()) {
        app_rules_ = {};
    }
}

void FengYuTextService::ApplyResolvedAppMode(bool allow_when_focused) {
    if (!allow_when_focused && had_focus_ && app_mode_applied_) return;
    const auto remembered =
        (remember_app_mode_ && !current_process_.empty())
            ? fengyu::ReadRememberedAppMode(current_process_)
            : std::nullopt;
    const auto resolved = fengyu::ResolveAppInputMode(
        current_process_, app_rules_, remember_app_mode_, remembered);
    if (resolved.has_value()) {
        const bool target_ascii = (*resolved == fengyu::AppInputMode::Ascii);
        if (ascii_mode_ != target_ascii) {
            ascii_mode_ = target_ascii;
            if (language_bar_button_) language_bar_button_->NotifyModeChanged();
        }
    }
    app_mode_applied_ = true;
}

void FengYuTextService::ReloadAllSettings(bool apply_app_mode) {
    state_->ReloadSchema();
    full_width_ = ReadConfiguredBool(kFullWidthValue, false);
    punctuation_.chinese = !ReadConfiguredBool(kAsciiPunctuationValue, false);
    for (const auto &toggle : kPunctuationToggles) {
        punctuation_.*toggle.field =
            ReadConfiguredBool(toggle.value, FyPunctuationOptions{}.*toggle.field);
    }
    auto_pair_punct_ = fengyu::AutoPairPunctuation();
    traditional_ = ReadConfiguredBool(kTraditionalValue, false);
    light_candidate_theme_ =
        ReadConfiguredBool(kCandidateLightThemeValue, false);
    remember_app_mode_ = fengyu::RememberAppMode();
    appearance_ = fengyu::ReadCandidateAppearance();
    state_->EnsureDataDirectoryCurrent();
    ReloadAppRulesIfChanged(apply_app_mode);

    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_);
    state_->SetCandidateTheme(light_candidate_theme_);
    state_->SetCandidateAppearance(appearance_);
    if (apply_app_mode) {
        ApplyResolvedAppMode(true);
    }
}

void FengYuTextService::ReloadCustomPhrases() {
    for (const auto &context : state_->Drain()) {
        QueueEditSession(context, client_id_, L"", L"");
    }
    state_->ReloadDictionary();
}

HRESULT FengYuTextService::ManageCustomPhrasesFromLanguageBar() {
    const auto result = fengyu::ShowCustomPhraseEditor(GetForegroundWindow());
    if (result != fengyu::CustomPhraseEditorResult::Saved) return S_FALSE;
    ReloadCustomPhrases();
    return S_OK;
}

HRESULT FengYuTextService::OnPreservedKey(ITfContext *, REFGUID, BOOL *eaten) {
    if (!eaten) {
        return E_POINTER;
    }
    *eaten = FALSE;
    return S_OK;
}

HRESULT FengYuTextService::OnInitDocumentMgr(ITfDocumentMgr *) {
    DebugLog("init-document-manager");
    return S_OK;
}

HRESULT FengYuTextService::OnUninitDocumentMgr(ITfDocumentMgr *document_manager) {
    RemoveDocumentManager(document_manager);
    return S_OK;
}

HRESULT FengYuTextService::OnSetFocus(BOOL foreground) {
    if (!foreground) {
        had_focus_ = false;
        return S_OK;
    }
    if (state_->HasActiveComposition()) {
        had_focus_ = true;
        return S_OK;
    }
    const bool gaining_app_focus = !had_focus_ || !app_mode_applied_;
    if (gaining_app_focus) {
        ReloadAllSettings(false);
        if (state_->CustomPhrasesChanged()) {
            ReloadCustomPhrases();
        }
        ApplyResolvedAppMode(true);
    }
    had_focus_ = true;
    return S_OK;
}

HRESULT FengYuTextService::OnSetFocus(
    ITfDocumentMgr *focused, ITfDocumentMgr *previous) {
    if (previous && previous != focused) {
        RemoveDocumentManager(previous);
    }
    if (!focused) {
        had_focus_ = false;
        return S_OK;
    }
    const bool gaining_app_focus = !had_focus_ || !app_mode_applied_;
    ReloadAllSettings(false);
    if (state_->CustomPhrasesChanged()) {
        ReloadCustomPhrases();
    }
    if (gaining_app_focus && !state_->HasActiveComposition()) {
        ApplyResolvedAppMode(true);
    }
    had_focus_ = true;
    ITfContext *context = nullptr;
    if (SUCCEEDED(focused->GetTop(&context)) && context) {
        ConfigureInputMode(context);
        context->Release();
    }
    return S_OK;
}

HRESULT FengYuTextService::OnPushContext(ITfContext *) {
    return S_OK;
}

HRESULT FengYuTextService::OnPopContext(ITfContext *context) {
    RemoveContext(context);
    return S_OK;
}

HRESULT FengYuTextService::GetType(GUID *type) {
    if (!type) return E_POINTER;
    *type = CLSID_FengYuTextService;
    return S_OK;
}

HRESULT FengYuTextService::GetDescription(BSTR *description) {
    if (!description) return E_POINTER;
    *description = SysAllocString(L"风语输入法功能");
    return *description ? S_OK : E_OUTOFMEMORY;
}

HRESULT FengYuTextService::GetFunction(
    REFGUID, REFIID riid, IUnknown **function) {
    if (!function) return E_POINTER;
    *function = nullptr;
    if (riid != IID_ITfFnConfigure && riid != IID_ITfFunction) {
        return E_NOINTERFACE;
    }
    auto *configure = new FengYuConfigureFunction();
    const HRESULT result = configure->QueryInterface(riid,
                                                      reinterpret_cast<void **>(function));
    configure->Release();
    return result;
}

void FengYuTextService::RemoveContext(ITfContext *context) {
    if (const auto removed = state_->Remove(context)) {
        QueueEditSession(removed, client_id_, L"", L"");
    }
}

void FengYuTextService::RemoveDocumentManager(ITfDocumentMgr *document_manager) {
    if (!document_manager) {
        return;
    }
    ITfContext *context = nullptr;
    if (SUCCEEDED(document_manager->GetTop(&context)) && context) {
        RemoveContext(context);
        context->Release();
    }
}

void FengYuTextService::ConfigureInputMode(ITfContext *context) {
    if (!context || client_id_ == TF_CLIENTID_NULL) {
        return;
    }
    ITfCompartmentMgr *manager = nullptr;
    HRESULT result = context->QueryInterface(
        IID_ITfCompartmentMgr, reinterpret_cast<void **>(&manager));
    if (FAILED(result)) {
        DebugLog("input-mode-compartment-manager", result);
        return;
    }
    auto set_compartment = [&](REFGUID guid, LONG value) {
        ITfCompartment *compartment = nullptr;
        HRESULT set_result = manager->GetCompartment(guid, &compartment);
        if (SUCCEEDED(set_result)) {
            VARIANT variant;
            VariantInit(&variant);
            variant.vt = VT_I4;
            variant.lVal = value;
            set_result = compartment->SetValue(client_id_, &variant);
            VariantClear(&variant);
            compartment->Release();
        }
        DebugLog("input-mode-compartment", set_result);
    };
    set_compartment(GUID_COMPARTMENT_KEYBOARD_OPENCLOSE, 1);
    set_compartment(GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION,
                    TF_CONVERSIONMODE_NATIVE | TF_SENTENCEMODE_NONE);
    manager->Release();
}

void FengYuTextService::RegisterLanguageBarItem() {
    if (!thread_manager_ || language_bar_item_manager_ || language_bar_item_) {
        return;
    }
    // Match Microsoft's SampleIME: the language-bar manager must belong to
    // the ITfThreadMgr instance that activated this text service.
    HRESULT result = thread_manager_->QueryInterface(
        IID_ITfLangBarItemMgr,
        reinterpret_cast<void **>(&language_bar_item_manager_));
    DebugLog("language-bar-thread-manager", result);
    if (FAILED(result) || !language_bar_item_manager_) {
        DebugLog("language-bar-item-manager", result);
        language_bar_item_manager_ = nullptr;
        return;
    }
    auto *button = new FengYuLanguageBarButton(this);
    result = language_bar_item_manager_->AddItem(button);
    if (SUCCEEDED(result)) {
        language_bar_item_ = button;
        language_bar_button_ = button;
        DebugLog("language-bar-item-added");
    } else {
        DebugLog("language-bar-item-add", result);
        button->Release();
        language_bar_item_manager_->Release();
        language_bar_item_manager_ = nullptr;
    }
}

void FengYuTextService::UnregisterLanguageBarItem() {
    if (language_bar_button_) {
        language_bar_button_->Detach();
        language_bar_button_ = nullptr;
    }
    if (language_bar_item_manager_ && language_bar_item_) {
        const HRESULT result = language_bar_item_manager_->RemoveItem(
            language_bar_item_);
        DebugLog("language-bar-item-removed", result);
        language_bar_item_->Release();
        language_bar_item_ = nullptr;
    }
    if (language_bar_item_manager_) {
        language_bar_item_manager_->Release();
        language_bar_item_manager_ = nullptr;
    }
}

class FengYuClassFactory final : public IClassFactory {
public:
    FengYuClassFactory() {
        InterlockedIncrement(&g_object_count);
    }

    ~FengYuClassFactory() {
        InterlockedDecrement(&g_object_count);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **object) override {
        if (!object) {
            return E_POINTER;
        }
        *object = nullptr;
        if (riid != IID_IUnknown && riid != IID_IClassFactory) {
            return E_NOINTERFACE;
        }
        *object = static_cast<IClassFactory *>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return InterlockedIncrement(&refs_);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG refs = InterlockedDecrement(&refs_);
        if (refs == 0) {
            delete this;
        }
        return refs;
    }

    HRESULT STDMETHODCALLTYPE CreateInstance(
        IUnknown *outer, REFIID riid, void **object) override {
        if (!object) {
            return E_POINTER;
        }
        *object = nullptr;
        if (outer) {
            return CLASS_E_NOAGGREGATION;
        }
        auto *service = new FengYuTextService;
        const HRESULT result = service->QueryInterface(riid, object);
        service->Release();
        return result;
    }

    HRESULT STDMETHODCALLTYPE LockServer(BOOL lock) override {
        if (lock) {
            InterlockedIncrement(&g_server_lock_count);
        } else if (InterlockedCompareExchange(&g_server_lock_count, 0, 0) > 0) {
            InterlockedDecrement(&g_server_lock_count);
        }
        return S_OK;
    }

private:
    LONG refs_ = 1;
};

STDAPI DllGetClassObject(REFCLSID clsid, REFIID riid, void **object) {
    if (!object) {
        return E_POINTER;
    }
    *object = nullptr;
    if (clsid != CLSID_FengYuTextService) {
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    auto *factory = new FengYuClassFactory;
    const HRESULT result = factory->QueryInterface(riid, object);
    factory->Release();
    return result;
}

STDAPI DllCanUnloadNow() {
    return InterlockedCompareExchange(&g_object_count, 0, 0) == 0 &&
                   InterlockedCompareExchange(&g_server_lock_count, 0, 0) == 0
               ? S_OK
               : S_FALSE;
}
#endif

#include "FengYuTextService.h"
#include "../CandidateWindow/CandidateWindow.h"
#include "../Settings/AppearanceSettingsDialog.h"
#include "../Settings/AppModeRules.h"
#include "../Settings/CustomPhraseEditor.h"
#include "../Settings/CustomPhraseStore.h"
#include "../Settings/CustomPhraseSync.h"
#include "../Settings/SettingsStore.h"
#include "WindowsTranslationClient.h"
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

constexpr wchar_t kTranslationMarshalClass[] =
    L"WindWhisperTranslationMarshalWindow";
constexpr UINT kMsgTranslationResult = WM_APP + 101;
constexpr size_t kTranslationPageSize = 9;

std::string LoadBundledTranslationGlossary() {
    HMODULE module = nullptr;
    if (!GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&LoadBundledTranslationGlossary),
            &module) ||
        !module) {
        return {};
    }
    wchar_t module_path[32768]{};
    const DWORD len = GetModuleFileNameW(
        module, module_path, static_cast<DWORD>(std::size(module_path)));
    if (len == 0 || len >= std::size(module_path)) {
        return {};
    }
    const std::filesystem::path path =
        std::filesystem::path(std::wstring_view(module_path, len))
            .parent_path() /
        L"zh-en.tsv";
    std::error_code ec;
    if (!std::filesystem::exists(path, ec) || ec) {
        return {};
    }
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    if (!input) {
        return {};
    }
    const std::streamsize size = input.tellg();
    if (size <= 0) {
        return {};
    }
    std::string contents(static_cast<size_t>(size), '\0');
    input.seekg(0, std::ios::beg);
    if (!input.read(contents.data(), size)) {
        return {};
    }
    return contents;
}

struct PunctuationOptionField {
    const char *option;
    bool FyPunctuationOptions::*field;
};
constexpr PunctuationOptionField kPunctuationOptionFields[] = {
    {"punct_bracket", &FyPunctuationOptions::bracket},
    {"punct_angle", &FyPunctuationOptions::angle},
    {"punct_backslash", &FyPunctuationOptions::backslash},
    {"punct_caret", &FyPunctuationOptions::caret},
    {"punct_underscore", &FyPunctuationOptions::underscore},
    {"punct_yuan", &FyPunctuationOptions::yuan},
};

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
    POINT last_candidate_point{0, 0};
    UINT last_candidate_dpi = 96;
    HWND last_candidate_owner = nullptr;
    bool has_candidate_anchor = false;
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
        schema_ = fengyu::ConfiguredSchema();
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
        candidate_window_.Hide();
        sessions_.clear();
        ResolveEngine();
        std::lock_guard<std::mutex> guard(engine_mutex_);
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
                    const std::string glossary = LoadBundledTranslationGlossary();
                    if (!glossary.empty()) {
                        fy_engine_load_translation_glossary(
                            engine, glossary.data(), glossary.size());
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

    void ReloadSchema() {
        schema_ = fengyu::ConfiguredSchema();
        for (const auto &entry : sessions_) {
            if (entry.second && entry.second->session) {
                fy_session_select_schema(entry.second->session, schema_.c_str(),
                                         schema_.size());
            }
        }
    }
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
    void HideCandidateWindow() { candidate_window_.Hide(); }
    std::vector<std::pair<std::string, std::string>> LookupTranslations(
        std::string_view utf8_text, size_t max_results) {
        std::vector<std::pair<std::string, std::string>> results;
        if (utf8_text.empty() || max_results == 0) return results;
        std::lock_guard<std::mutex> guard(engine_mutex_);
        fy_engine *engine = ResolveEngineLocked();
        if (!engine) return results;
        const size_t cap = (std::min)(max_results, static_cast<size_t>(16));
        const char *ptrs[16]{};
        size_t lens[16]{};
        const char *phon_ptrs[16]{};
        size_t phon_lens[16]{};
        const size_t found = fy_engine_lookup_translations(
            engine, utf8_text.data(), utf8_text.size(), ptrs, lens, phon_ptrs,
            phon_lens, cap);
        results.reserve(found);
        for (size_t i = 0; i < found; ++i) {
            std::string text = (ptrs[i] && lens[i] > 0)
                                   ? std::string(ptrs[i], lens[i])
                                   : std::string{};
            if (text.empty()) continue;
            std::string phon = (phon_ptrs[i] && phon_lens[i] > 0)
                                   ? std::string(phon_ptrs[i], phon_lens[i])
                                   : std::string{};
            results.emplace_back(std::move(text), std::move(phon));
        }
        return results;
    }
    void SetPreferences(bool full_width, const FyPunctuationOptions &punctuation,
                        bool traditional, bool auto_pair_punct,
                        bool show_english_gloss, bool show_phonetic) {
        full_width_ = full_width;
        punctuation_ = punctuation;
        traditional_ = traditional;
        auto_pair_punct_ = auto_pair_punct;
        show_english_gloss_ = show_english_gloss;
        show_phonetic_ = show_phonetic;
        for (const auto &entry : sessions_) ApplyPreferences(entry.second->session);
    }

    void ApplyPreferences(fy_session *session) const {
        if (!session) return;
        fy_session_set_option(session, "full_shape", 10, full_width_ ? 1 : 0);
        fy_session_set_option(session, "ascii_punct", 11,
                              punctuation_.chinese ? 0 : 1);
        fy_session_set_option(session, "auto_pair_punct", 15,
                              auto_pair_punct_ ? 1 : 0);
        for (const auto &item : kPunctuationOptionFields) {
            fy_session_set_option(session, item.option, strlen(item.option),
                                  punctuation_.*item.field ? 1 : 0);
        }
        fy_session_set_option(session, "traditional", 11, traditional_ ? 1 : 0);
        fy_session_set_option(session, "show_english_gloss", 18,
                              show_english_gloss_ ? 1 : 0);
        fy_session_set_option(session, "show_phonetic", 13,
                              show_phonetic_ ? 1 : 0);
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
        return ResolveEngineLocked();
    }

    fy_engine *ResolveEngineLocked() {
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
    bool show_english_gloss_ = false;
    bool show_phonetic_ = false;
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
        const auto result = fengyu::ShowAppearanceSettingsDialog(
            parent, fengyu::CurrentProcessExecutableName());
        DebugLog("configure-show-settings-dialog",
                 result == fengyu::AppearanceSettingsResult::Saved ? S_OK : S_FALSE);
        return result == fengyu::AppearanceSettingsResult::Saved ? S_OK
                                                                 : S_FALSE;
    }

private:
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
        if (!menu) return E_OUTOFMEMORY;

        const std::string schema = fengyu::ConfiguredSchema();
        const wchar_t *schema_name =
            schema == "flypyPhonetic"
                ? L"小鹤双拼"
                : (schema == "fullPinyin" ? L"风语全拼" : L"小鹤音形");
        const std::wstring status_text =
            std::wstring(IsAsciiMode() ? L"当前：英文模式（"
                                       : L"当前：中文模式（") +
            schema_name + L"）";
        AppendMenuW(menu, MF_STRING | MF_DISABLED, 0, status_text.c_str());
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, 141, L"风语设置...");
        AppendMenuW(menu, MF_STRING, 140, L"管理自定义词组...");
        if (point.x == 0 && point.y == 0) GetCursorPos(&point);
        const UINT command = TrackPopupMenu(
            menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
            point.x, point.y, 0, GetForegroundWindow(), nullptr);
        HRESULT result = S_OK;
        if (command == 141) {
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
        const wchar_t *settings_text = L"风语设置...";
        HRESULT result = menu->AddMenuItem(
            141, 0, nullptr, nullptr, settings_text,
            static_cast<ULONG>(wcslen(settings_text)), nullptr);
        if (FAILED(result)) return result;
        const wchar_t *phrases_text = L"管理自定义词组...";
        return menu->AddMenuItem(
            140, 0, nullptr, nullptr, phrases_text,
            static_cast<ULONG>(wcslen(phrases_text)), nullptr);
    }
    HRESULT STDMETHODCALLTYPE OnMenuSelect(UINT id) override {
        if (id == 141) {
            return service_ ? service_->OpenAppearanceSettingsFromLanguageBar()
                            : E_FAIL;
        }
        if (id == 140) {
            return service_ ? service_->ManageCustomPhrasesFromLanguageBar()
                            : E_FAIL;
        }
        return S_FALSE;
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
                    ITfComposition *, const fy_snapshot &,
                    FengYuContextSession *session = nullptr);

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
                                   cookie, state_->composition, snapshot,
                                   state_.get());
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

struct AsyncTranslationPayload {
    uint64_t request_id = 0;
    fengyu::OnlineTranslationResult result;
};

struct FengYuTextService::TranslationPickerState {
    bool active = false;
    bool loading = false;
    bool selectable_items = false;
    uint64_t request_id = 0;
    ITfContext *context = nullptr;
    std::string source_utf8;
    std::vector<CandidateWindowItem> items;
    size_t highlighted = 0;
    size_t page = 0;
};

FengYuTextService::FengYuTextService()
    : current_process_(fengyu::CurrentProcessExecutableName()),
      translation_picker_(std::make_unique<TranslationPickerState>()),
      state_(std::make_unique<FengYuTextServiceState>()) {
    InterlockedIncrement(&g_object_count);
    state_->SetCandidateCallbacks(
        [this](size_t index) { SelectCandidateFromWindow(index); },
        [this](int delta) { PageCandidatesFromWindow(delta); });
}

namespace {
void ShowCandidates(
    CandidateWindow &window, ITfContext *context, TfEditCookie cookie,
    ITfComposition *composition, const fy_snapshot &snapshot,
    FengYuContextSession *session) {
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
    if (session) {
        session->last_candidate_point = point;
        session->last_candidate_dpi = dpi;
        session->last_candidate_owner = owner;
        session->has_candidate_anchor = true;
    }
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
        CreateTranslationMarshalWindow();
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
    ExitTranslationPicker(false);
    DestroyTranslationMarshalWindow();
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
    if (translation_picker_ && translation_picker_->active) {
        if (HandleTranslationPickerKey(context, virtual_key, true)) {
            *eaten = TRUE;
            DebugLog("test-translation-picker-key", S_OK, virtual_key, TRUE);
            return S_OK;
        }
    }
    if (!ascii_mode_ && translation_settings_.candidate_translation_enabled &&
        virtual_key == VK_RETURN && KeyStateDown(VK_CONTROL) &&
        !KeyStateDown(VK_MENU) && !KeyStateDown(VK_SHIFT) &&
        !KeyStateDown(VK_LWIN) && !KeyStateDown(VK_RWIN)) {
        if (const auto session = state_->Find(context)) {
            fy_snapshot snapshot{};
            if (fy_session_snapshot(session->session, &snapshot) &&
                snapshot.is_composing && snapshot.candidate_count > 0 &&
                snapshot.composition_len > 0 && snapshot.composition[0] != '=' &&
                snapshot.composition[0] != ';') {
                *eaten = TRUE;
                DebugLog("test-translation-trigger", S_OK, virtual_key, TRUE);
                return S_OK;
            }
        }
    }
    uint32_t key = 0;
    uint32_t modifiers = 0;
    *eaten = MapKey(context, virtual_key, &key, &modifiers) ? TRUE : FALSE;
    if (!*eaten && translation_picker_ && translation_picker_->active) {
        // Keys rejected by both the picker and MapKey stay with the host, so dismiss now
        // (OnKeyDown will not fire when OnTestKeyDown returns *eaten = FALSE).
        ExitTranslationPicker(false);
    }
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
    if (translation_picker_ && translation_picker_->active &&
        HandleTranslationPickerKey(context, virtual_key, false)) {
        *eaten = TRUE;
        DebugLog("translation-picker-key-eaten", S_OK, virtual_key, TRUE);
        return S_OK;
    }
    if (!ascii_mode_ && translation_settings_.candidate_translation_enabled &&
        virtual_key == VK_RETURN && KeyStateDown(VK_CONTROL) &&
        !KeyStateDown(VK_MENU) && !KeyStateDown(VK_SHIFT) &&
        !KeyStateDown(VK_LWIN) && !KeyStateDown(VK_RWIN) &&
        TriggerCandidateTranslation(context)) {
        *eaten = TRUE;
        DebugLog("translation-triggered", S_OK, virtual_key, TRUE);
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
    if (translation_picker_ && translation_picker_->active) {
        SelectTranslationItem(index);
        return;
    }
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
    if (translation_picker_ && translation_picker_->active) {
        PageTranslationPicker(delta);
        return;
    }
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
    ExitTranslationPicker(false);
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
    full_width_ = fengyu::FullWidth();
    punctuation_.chinese = !fengyu::AsciiPunctuation();
    const auto punct_settings = fengyu::ReadPunctuationSettings();
    punctuation_.bracket = punct_settings.bracket;
    punctuation_.angle = punct_settings.angle;
    punctuation_.backslash = punct_settings.backslash;
    punctuation_.caret = punct_settings.caret;
    punctuation_.underscore = punct_settings.underscore;
    punctuation_.yuan = punct_settings.yuan;
    auto_pair_punct_ = fengyu::AutoPairPunctuation();
    traditional_ = fengyu::Traditional();
    light_candidate_theme_ = fengyu::CandidateLightTheme();
    remember_app_mode_ = fengyu::RememberAppMode();
    appearance_ = fengyu::ReadCandidateAppearance();
    translation_settings_ = fengyu::ReadTranslationSettings();
    state_->EnsureDataDirectoryCurrent();
    ReloadAppRulesIfChanged(apply_app_mode);

    state_->SetPreferences(full_width_, punctuation_, traditional_,
                           auto_pair_punct_,
                           translation_settings_.show_english_gloss,
                           translation_settings_.show_phonetic);
    state_->SetCandidateTheme(light_candidate_theme_);
    state_->SetCandidateAppearance(appearance_);
    if (language_bar_button_) language_bar_button_->NotifyModeChanged();
    if (apply_app_mode) {
        ApplyResolvedAppMode(true);
    }
}

void FengYuTextService::ReloadCustomPhrases() {
    ExitTranslationPicker(false);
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
        ExitTranslationPicker(false);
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
        ExitTranslationPicker(false);
        RemoveDocumentManager(previous);
    }
    if (!focused) {
        ExitTranslationPicker(false);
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

void FengYuTextService::CreateTranslationMarshalWindow() {
    if (translation_marshal_hwnd_) return;
    HMODULE module = nullptr;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                           GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                       reinterpret_cast<LPCWSTR>(&TranslationMarshalWndProc),
                       &module);
    WNDCLASSW wc{};
    wc.lpfnWndProc = TranslationMarshalWndProc;
    wc.hInstance = module;
    wc.lpszClassName = kTranslationMarshalClass;
    RegisterClassW(&wc);
    translation_marshal_hwnd_ = CreateWindowExW(
        0, kTranslationMarshalClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
        nullptr, module, this);
}

void FengYuTextService::DestroyTranslationMarshalWindow() {
    if (translation_marshal_hwnd_) {
        DestroyWindow(translation_marshal_hwnd_);
        translation_marshal_hwnd_ = nullptr;
    }
}

LRESULT CALLBACK FengYuTextService::TranslationMarshalWndProc(
    HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    auto *service = reinterpret_cast<FengYuTextService *>(
        GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
        const auto *create = reinterpret_cast<const CREATESTRUCTW *>(lparam);
        service = static_cast<FengYuTextService *>(create->lpCreateParams);
        SetWindowLongPtrW(window, GWLP_USERDATA,
                          reinterpret_cast<LONG_PTR>(service));
        return TRUE;
    }
    if (message == kMsgTranslationResult) {
        if (service) {
            service->OnTranslationAsyncResult(lparam);
        } else {
            delete reinterpret_cast<AsyncTranslationPayload *>(lparam);
        }
        return 0;
    }
    if (message == WM_NCDESTROY) {
        SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

void FengYuTextService::RenderTranslationPicker(
    const std::shared_ptr<FengYuContextSession> &session) {
    if (!translation_picker_ || !translation_picker_->active || !session ||
        !session->candidate_window) {
        return;
    }
    POINT point = session->last_candidate_point;
    UINT dpi = session->last_candidate_dpi ? session->last_candidate_dpi : 96;
    HWND owner = session->last_candidate_owner;
    if (!owner || !IsWindow(owner)) {
        owner = GetFocus();
        if (!owner) owner = GetForegroundWindow();
    }
    if (!session->has_candidate_anchor) {
        if (!GetCaretPos(&point) || !owner || !ClientToScreen(owner, &point)) {
            GetCursorPos(&point);
        } else {
            point.y += 20;
        }
    }
    if (!session->candidate_window->Create(GetModuleHandleW(nullptr), owner)) {
        return;
    }
    const size_t total = translation_picker_->items.size();
    const size_t page_count =
        total == 0 ? 1
                   : (total + kTranslationPageSize - 1) / kTranslationPageSize;
    if (translation_picker_->page >= page_count) {
        translation_picker_->page = page_count - 1;
    }
    const size_t start = translation_picker_->page * kTranslationPageSize;
    const size_t end = (std::min)(total, start + kTranslationPageSize);
    std::vector<CandidateWindowItem> visible;
    for (size_t i = start; i < end; ++i) {
        visible.push_back(translation_picker_->items[i]);
    }
    const size_t highlighted =
        visible.empty()
            ? 0
            : (std::min)(translation_picker_->highlighted, visible.size() - 1);
    translation_picker_->highlighted = highlighted;
    session->candidate_window->ShowAt(point, dpi, visible, highlighted,
                                      translation_picker_->page, page_count);
}

void FengYuTextService::ExitTranslationPicker(bool restore_candidates) {
    if (!translation_picker_) return;
    ITfContext *context = translation_picker_->context;
    const bool was_active = translation_picker_->active;
    translation_picker_->active = false;
    translation_picker_->loading = false;
    translation_picker_->selectable_items = false;
    ++translation_picker_->request_id;
    translation_picker_->context = nullptr;
    translation_picker_->source_utf8.clear();
    translation_picker_->items.clear();
    translation_picker_->highlighted = 0;
    translation_picker_->page = 0;
    if (!was_active) return;

    if (restore_candidates && context) {
        if (const auto session = state_->Find(context)) {
            if (ApplySnapshotToContext(context, session)) {
                return;
            }
        }
    }
    state_->HideCandidateWindow();
}

void FengYuTextService::SelectTranslationItem(size_t visible_index) {
    if (!translation_picker_ || !translation_picker_->active) return;
    if (!translation_picker_->selectable_items) {
        ExitTranslationPicker(true);
        return;
    }
    const size_t abs_index =
        translation_picker_->page * kTranslationPageSize + visible_index;
    if (abs_index >= translation_picker_->items.size()) return;

    const std::wstring commit_text = translation_picker_->items[abs_index].text;
    ITfContext *context = translation_picker_->context;
    ExitTranslationPicker(false);

    if (!context) return;
    if (const auto session = state_->Find(context)) {
        fy_session_reset(session->session);
        QueueEditSession(session, client_id_, L"", commit_text, 0);
    }
}

void FengYuTextService::PageTranslationPicker(int delta) {
    if (!translation_picker_ || !translation_picker_->active ||
        !translation_picker_->selectable_items ||
        translation_picker_->items.empty()) {
        return;
    }
    const size_t page_count =
        (translation_picker_->items.size() + kTranslationPageSize - 1) /
        kTranslationPageSize;
    if (page_count <= 1) return;
    if (delta < 0 && translation_picker_->page > 0) {
        --translation_picker_->page;
    } else if (delta > 0 && translation_picker_->page + 1 < page_count) {
        ++translation_picker_->page;
    } else {
        return;
    }
    translation_picker_->highlighted = 0;
    RenderTranslationPicker(state_->Find(translation_picker_->context));
}

bool FengYuTextService::HandleTranslationPickerKey(
    ITfContext *context, WPARAM virtual_key, bool is_test_only) {
    if (!translation_picker_ || !translation_picker_->active) return false;
    const bool control = KeyStateDown(VK_CONTROL);
    const bool alt = KeyStateDown(VK_MENU);
    const bool win = KeyStateDown(VK_LWIN) || KeyStateDown(VK_RWIN);

    if (virtual_key == VK_RETURN && control && !alt && !win) {
        if (!is_test_only) ExitTranslationPicker(true);
        return true;
    }
    if (!control && !alt && !win && virtual_key >= '1' && virtual_key <= '9') {
        if (!is_test_only) {
            SelectTranslationItem(static_cast<size_t>(virtual_key - '1'));
        }
        return true;
    }
    if (!control && !alt && !win &&
        (virtual_key == VK_SPACE || virtual_key == VK_RETURN)) {
        if (!is_test_only) {
            SelectTranslationItem(translation_picker_->highlighted);
        }
        return true;
    }
    if (virtual_key == VK_ESCAPE || virtual_key == VK_BACK) {
        if (!is_test_only) ExitTranslationPicker(true);
        return true;
    }
    if (virtual_key == VK_UP || virtual_key == VK_LEFT) {
        if (!is_test_only) {
            if (translation_picker_->highlighted > 0) {
                --translation_picker_->highlighted;
                RenderTranslationPicker(state_->Find(context));
            } else if (translation_picker_->page > 0) {
                --translation_picker_->page;
                translation_picker_->highlighted = kTranslationPageSize - 1;
                RenderTranslationPicker(state_->Find(context));
            }
        }
        return true;
    }
    if (virtual_key == VK_DOWN || virtual_key == VK_RIGHT) {
        if (!is_test_only) {
            const size_t start = translation_picker_->page * kTranslationPageSize;
            const size_t remaining =
                translation_picker_->items.size() > start
                    ? (std::min)(kTranslationPageSize,
                                 translation_picker_->items.size() - start)
                    : 0;
            if (translation_picker_->highlighted + 1 < remaining) {
                ++translation_picker_->highlighted;
                RenderTranslationPicker(state_->Find(context));
            } else if (start + kTranslationPageSize <
                       translation_picker_->items.size()) {
                ++translation_picker_->page;
                translation_picker_->highlighted = 0;
                RenderTranslationPicker(state_->Find(context));
            }
        }
        return true;
    }
    if (virtual_key == VK_OEM_MINUS || virtual_key == VK_PRIOR) {
        if (!is_test_only) PageTranslationPicker(-1);
        return true;
    }
    if (virtual_key == VK_OEM_PLUS || virtual_key == VK_NEXT ||
        virtual_key == VK_TAB) {
        if (!is_test_only) PageTranslationPicker(1);
        return true;
    }

    if (!is_test_only) {
        ExitTranslationPicker(false);
    }
    return false;
}

struct OnlineTranslationThreadParams {
    fengyu::TranslationSettings settings;
    std::string api_key;
    std::string source_utf8;
    uint64_t request_id = 0;
    HWND marshal_hwnd = nullptr;
};

static DWORD WINAPI RunOnlineTranslationThread(LPVOID raw_param) {
    HMODULE module = nullptr;
    GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                       reinterpret_cast<LPCWSTR>(&RunOnlineTranslationThread),
                       &module);
    {
        std::unique_ptr<OnlineTranslationThreadParams> params(
            static_cast<OnlineTranslationThreadParams *>(raw_param));
        if (params) {
            fengyu::OnlineTranslationResult result =
                fengyu::TranslateOnlineSync(params->settings, params->api_key,
                                            params->source_utf8);
            auto *payload = new AsyncTranslationPayload{params->request_id,
                                                        std::move(result)};
            if (!params->marshal_hwnd || !IsWindow(params->marshal_hwnd) ||
                !PostMessageW(params->marshal_hwnd, kMsgTranslationResult, 0,
                              reinterpret_cast<LPARAM>(payload))) {
                delete payload;
            }
        }
    }
    InterlockedDecrement(&g_object_count);
    if (module) {
        FreeLibraryAndExitThread(module, 0);
    }
    return 0;
}

bool FengYuTextService::TriggerCandidateTranslation(ITfContext *context) {
    if (!translation_picker_ || !context) return false;
    const auto session = state_->Find(context);
    if (!session || !session->session) return false;

    fy_snapshot snapshot{};
    if (!fy_session_snapshot(session->session, &snapshot) ||
        !snapshot.is_composing || snapshot.candidate_count == 0 ||
        snapshot.composition_len == 0 || snapshot.composition[0] == '=' ||
        snapshot.composition[0] == ';') {
        return false;
    }
    const size_t index = snapshot.highlighted < snapshot.candidate_count
                             ? snapshot.highlighted
                             : 0;
    const fy_candidate &candidate = snapshot.candidates[index];
    if (!candidate.text || candidate.text_len == 0) return false;

    std::string source_utf8(candidate.text, candidate.text_len);
    const std::wstring source_wide = Utf8ToWide(candidate.text, candidate.text_len);

    translation_picker_->active = true;
    translation_picker_->loading = false;
    translation_picker_->selectable_items = false;
    ++translation_picker_->request_id;
    translation_picker_->context = context;
    translation_picker_->source_utf8 = source_utf8;
    translation_picker_->items.clear();
    translation_picker_->highlighted = 0;
    translation_picker_->page = 0;

    // Layer 1: Local offline ECDICT glossary (English target).
    if (translation_settings_.target_language ==
        fengyu::TranslationTargetLanguage::English) {
        const auto offline_items = state_->LookupTranslations(source_utf8, 9);
        if (!offline_items.empty()) {
            for (const auto &entry : offline_items) {
                std::wstring text =
                    Utf8ToWide(entry.first.data(), entry.first.size());
                if (text.empty()) continue;
                std::wstring comment;
                if (translation_settings_.show_phonetic &&
                    !entry.second.empty()) {
                    comment = L"/" +
                              Utf8ToWide(entry.second.data(),
                                         entry.second.size()) +
                              L"/ ";
                }
                comment += L"[词典]";
                translation_picker_->items.push_back(
                    {std::move(text), std::move(comment)});
            }
            if (translation_picker_->items.size() == 1) {
                translation_picker_->selectable_items = true;
                SelectTranslationItem(0);
                return true;
            }
            if (!translation_picker_->items.empty()) {
                translation_picker_->selectable_items = true;
                RenderTranslationPicker(session);
                return true;
            }
        }
    }

    // Layer 3: User-configured online translation (no Layer 2 on Windows).
    if (translation_settings_.online_provider ==
        fengyu::OnlineTranslationProvider::None) {
        translation_picker_->items.push_back(
            {L"未找到离线词条：" + source_wide,
             L"请在“设置→翻译”启用在线翻译 (Esc 返回)"});
        RenderTranslationPicker(session);
        return true;
    }

    if (fengyu::IsRestrictedTranslationHostProcess(current_process_)) {
        translation_picker_->items.push_back(
            {L"当前终端或密码管理器已禁用在线翻译",
             fengyu::Utf8ToWideString(current_process_) + L" (Esc 返回)"});
        RenderTranslationPicker(session);
        return true;
    }

    const std::string api_key = fengyu::ReadTranslationApiKey();
    const uint64_t request_id = translation_picker_->request_id;
    HWND marshal_hwnd = translation_marshal_hwnd_;

    translation_picker_->loading = true;
    translation_picker_->items.push_back(
        {L"正在翻译“" + source_wide + L"”…", L"Esc 取消"});
    RenderTranslationPicker(session);

    auto *params = new OnlineTranslationThreadParams{
        translation_settings_, api_key, source_utf8, request_id, marshal_hwnd};
    InterlockedIncrement(&g_object_count);
    HANDLE worker = CreateThread(nullptr, 0, RunOnlineTranslationThread, params,
                                 0, nullptr);
    if (worker) {
        CloseHandle(worker);
    } else {
        InterlockedDecrement(&g_object_count);
        delete params;
        translation_picker_->loading = false;
        translation_picker_->items.clear();
        translation_picker_->items.push_back(
            {L"在线翻译失败", L"无法启动请求线程 (Esc 返回)"});
        RenderTranslationPicker(session);
    }
    return true;
}

void FengYuTextService::OnTranslationAsyncResult(LPARAM lparam) {
    std::unique_ptr<AsyncTranslationPayload> payload(
        reinterpret_cast<AsyncTranslationPayload *>(lparam));
    if (!payload || !translation_picker_ || !translation_picker_->active ||
        payload->request_id != translation_picker_->request_id) {
        return;
    }
    translation_picker_->loading = false;
    translation_picker_->items.clear();
    translation_picker_->highlighted = 0;
    translation_picker_->page = 0;

    const auto session = state_->Find(translation_picker_->context);
    if (!session) {
        ExitTranslationPicker(false);
        return;
    }

    if (payload->result.success) {
        for (const auto &utf8 : payload->result.candidates) {
            std::wstring text = fengyu::Utf8ToWideString(utf8);
            if (!text.empty()) {
                translation_picker_->items.push_back(
                    {std::move(text), L"[在线翻译]"});
            }
        }
    }
    if (translation_picker_->items.size() == 1) {
        translation_picker_->selectable_items = true;
        SelectTranslationItem(0);
        return;
    }
    if (!translation_picker_->items.empty()) {
        translation_picker_->selectable_items = true;
    } else {
        translation_picker_->selectable_items = false;
        const std::wstring err = payload->result.error_message.empty()
                                     ? L"未获取到翻译结果"
                                     : payload->result.error_message;
        translation_picker_->items.push_back(
            {L"在线翻译失败", err + L" (Esc 返回)"});
    }
    RenderTranslationPicker(session);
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
    if (translation_picker_ && translation_picker_->active &&
        translation_picker_->context == context) {
        ExitTranslationPicker(false);
    }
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

#include "WindowsTranslationClient.h"

#include "../../../Core/src/translation_protocol.h"

#ifdef _WIN32
#include <windows.h>
#include <winhttp.h>

#include <string>
#include <vector>

namespace fengyu {
namespace {

class ScopedHInternet final {
public:
    explicit ScopedHInternet(HINTERNET handle = nullptr) : handle_(handle) {}
    ~ScopedHInternet() {
        if (handle_) {
            WinHttpCloseHandle(handle_);
        }
    }
    ScopedHInternet(const ScopedHInternet &) = delete;
    ScopedHInternet &operator=(const ScopedHInternet &) = delete;

    HINTERNET get() const { return handle_; }
    explicit operator bool() const { return handle_ != nullptr; }

private:
    HINTERNET handle_ = nullptr;
};

windwhisper::TranslationProvider ToProtocolProvider(
    OnlineTranslationProvider provider) {
    switch (provider) {
    case OnlineTranslationProvider::OpenAI:
        return windwhisper::TranslationProvider::OpenAI;
    case OnlineTranslationProvider::DeepL:
        return windwhisper::TranslationProvider::DeepL;
    case OnlineTranslationProvider::None:
    default:
        return windwhisper::TranslationProvider::None;
    }
}

std::wstring FormatWinHttpError(const wchar_t *prefix, DWORD error_code) {
    return std::wstring(prefix) + L" (错误码 " + std::to_wstring(error_code) +
           L")";
}

}  // namespace

bool IsRestrictedTranslationHostProcess(std::string_view process_name) {
    return windwhisper::IsRestrictedWindowsProcess(process_name);
}

OnlineTranslationResult TranslateOnlineSync(
    const TranslationSettings &settings,
    const std::string &api_key,
    const std::string &utf8_text) {
    OnlineTranslationResult result;
    const auto provider = ToProtocolProvider(settings.online_provider);
    if (provider == windwhisper::TranslationProvider::None) {
        result.error_message = L"在线翻译服务未启用。";
        return result;
    }

    const std::string endpoint_utf8 = WideToUtf8String(
        settings.online_provider == OnlineTranslationProvider::OpenAI
            ? settings.open_ai_endpoint
            : settings.deep_l_endpoint);
    const std::string model_utf8 = WideToUtf8String(settings.open_ai_model);
    const std::string target_lang =
        TranslationTargetLanguageCode(settings.target_language);

    const windwhisper::TranslationHttpRequest req =
        windwhisper::BuildTranslationRequest(
            provider, endpoint_utf8, api_key, model_utf8, utf8_text,
            target_lang);
    if (!req.valid) {
        result.error_message = Utf8ToWideString(req.error);
        if (result.error_message.empty()) {
            result.error_message = L"在线翻译请求配置无效。";
        }
        return result;
    }

    const std::wstring host = Utf8ToWideString(req.url.host);
    const std::wstring path = Utf8ToWideString(req.url.path_and_query);
    if (host.empty() || path.empty()) {
        result.error_message = L"无效的翻译服务端点 URL。";
        return result;
    }

    ScopedHInternet session(WinHttpOpen(
        L"WindWhisperInputMethod/1.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
        WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0));
    if (!session) {
        result.error_message = FormatWinHttpError(L"无法初始化 HTTP 会话",
                                                  GetLastError());
        return result;
    }

    WinHttpSetTimeouts(session.get(), 5000, 5000, 5000, 5000);

    ScopedHInternet connection(WinHttpConnect(
        session.get(), host.c_str(),
        static_cast<INTERNET_PORT>(req.url.port), 0));
    if (!connection) {
        result.error_message = FormatWinHttpError(L"无法连接翻译服务器",
                                                  GetLastError());
        return result;
    }

    const DWORD flags = req.url.is_https ? WINHTTP_FLAG_SECURE : 0;
    ScopedHInternet request(WinHttpOpenRequest(
        connection.get(), L"POST", path.c_str(), nullptr, WINHTTP_NO_REFERER,
        WINHTTP_DEFAULT_ACCEPT_TYPES, flags));
    if (!request) {
        result.error_message = FormatWinHttpError(L"无法创建 HTTP 请求",
                                                  GetLastError());
        return result;
    }

    auto SanitizeHeaderPart = [](std::string_view part) {
        std::string clean;
        clean.reserve(part.size());
        for (char c : part) {
            if (c != '\r' && c != '\n') clean.push_back(c);
        }
        return clean;
    };
    std::wstring headers_wide;
    for (const auto &header : req.headers) {
        headers_wide += Utf8ToWideString(SanitizeHeaderPart(header.first));
        headers_wide += L": ";
        headers_wide += Utf8ToWideString(SanitizeHeaderPart(header.second));
        headers_wide += L"\r\n";
    }
    if (!headers_wide.empty()) {
        if (!WinHttpAddRequestHeaders(
                request.get(), headers_wide.c_str(),
                static_cast<DWORD>(headers_wide.size()),
                WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE)) {
            result.error_message = FormatWinHttpError(L"添加 HTTP 请求头失败",
                                                      GetLastError());
            return result;
        }
    }

    if (!WinHttpSendRequest(
            request.get(), WINHTTP_NO_ADDITIONAL_HEADERS, 0,
            const_cast<char *>(req.body_json.data()),
            static_cast<DWORD>(req.body_json.size()),
            static_cast<DWORD>(req.body_json.size()), 0)) {
        result.error_message = FormatWinHttpError(L"发送翻译请求失败",
                                                  GetLastError());
        return result;
    }

    if (!WinHttpReceiveResponse(request.get(), nullptr)) {
        result.error_message = FormatWinHttpError(L"接收翻译响应超时或失败",
                                                  GetLastError());
        return result;
    }

    DWORD status_code = 0;
    DWORD status_size = sizeof(status_code);
    WinHttpQueryHeaders(
        request.get(),
        WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
        WINHTTP_HEADER_NAME_BY_INDEX, &status_code, &status_size,
        WINHTTP_NO_HEADER_INDEX);

    constexpr size_t kMaxResponseBytes = 1024 * 1024;
    std::string response_body;
    DWORD available = 0;
    while (response_body.size() < kMaxResponseBytes &&
           WinHttpQueryDataAvailable(request.get(), &available) &&
           available > 0) {
        const size_t remaining = kMaxResponseBytes - response_body.size();
        const DWORD to_read = static_cast<DWORD>(
            (std::min)(static_cast<size_t>(available), remaining));
        if (to_read == 0) break;
        std::string chunk(to_read, '\0');
        DWORD downloaded = 0;
        if (!WinHttpReadData(request.get(), chunk.data(), to_read,
                             &downloaded) ||
            downloaded == 0) {
            break;
        }
        chunk.resize(downloaded);
        response_body += chunk;
    }

    if (status_code < 200 || status_code >= 300) {
        result.error_message = L"翻译服务返回 HTTP " +
                               std::to_wstring(status_code);
        return result;
    }

    result.candidates = windwhisper::ParseTranslationResponse(
        provider, endpoint_utf8, response_body);
    if (result.candidates.empty()) {
        result.error_message = L"未从翻译响应中解析到有效结果。";
        return result;
    }
    result.success = true;
    return result;
}

OnlineTranslationResult TestOnlineTranslationConnection(
    const TranslationSettings &settings,
    const std::string &api_key) {
    return TranslateOnlineSync(settings, api_key, "\xE4\xBD\xA0\xE5\xA5\xBD");
}

}  // namespace fengyu
#endif

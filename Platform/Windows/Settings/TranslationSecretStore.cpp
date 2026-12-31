#include "SettingsStore.h"

#ifdef _WIN32
#include <windows.h>
#include <dpapi.h>

#include <filesystem>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

namespace fengyu {

std::string ReadTranslationApiKey() {
    const std::filesystem::path path = TranslationSecretFilePath();
    if (path.empty()) return {};
    std::error_code ec;
    if (!std::filesystem::exists(path, ec) || ec) return {};

    std::ifstream input(path, std::ios::binary);
    if (!input) return {};
    std::vector<BYTE> encrypted((std::istreambuf_iterator<char>(input)),
                                std::istreambuf_iterator<char>());
    if (encrypted.empty()) return {};

    DATA_BLOB in_blob{};
    in_blob.pbData = encrypted.data();
    in_blob.cbData = static_cast<DWORD>(encrypted.size());
    DATA_BLOB out_blob{};
    if (!CryptUnprotectData(&in_blob, nullptr, nullptr, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &out_blob)) {
        return {};
    }
    std::string result(reinterpret_cast<const char *>(out_blob.pbData),
                       out_blob.cbData);
    if (out_blob.pbData) {
        SecureZeroMemory(out_blob.pbData, out_blob.cbData);
        LocalFree(out_blob.pbData);
    }
    return result;
}

bool WriteTranslationApiKey(const std::string &raw_api_key) {
    const std::filesystem::path path = TranslationSecretFilePath();
    if (path.empty()) return false;

    size_t begin = 0;
    size_t end = raw_api_key.size();
    while (begin < end && (raw_api_key[begin] == ' ' || raw_api_key[begin] == '\t' ||
                           raw_api_key[begin] == '\r' || raw_api_key[begin] == '\n')) {
        ++begin;
    }
    while (end > begin &&
           (raw_api_key[end - 1] == ' ' || raw_api_key[end - 1] == '\t' ||
            raw_api_key[end - 1] == '\r' || raw_api_key[end - 1] == '\n')) {
        --end;
    }
    const std::string api_key = raw_api_key.substr(begin, end - begin);

    std::error_code ec;
    if (api_key.empty()) {
        std::filesystem::remove(path, ec);
        return !ec;
    }

    std::filesystem::create_directories(path.parent_path(), ec);
    if (ec) return false;

    DATA_BLOB in_blob{};
    in_blob.pbData = reinterpret_cast<BYTE *>(const_cast<char *>(api_key.data()));
    in_blob.cbData = static_cast<DWORD>(api_key.size());
    DATA_BLOB out_blob{};
    if (!CryptProtectData(&in_blob, L"WindWhisperTranslationApiKey", nullptr,
                          nullptr, nullptr, CRYPTPROTECT_UI_FORBIDDEN,
                          &out_blob)) {
        return false;
    }

    std::filesystem::path temp_path = path;
    temp_path += L".tmp";
    bool ok = false;
    {
        std::ofstream output(temp_path, std::ios::binary | std::ios::trunc);
        if (output) {
            output.write(reinterpret_cast<const char *>(out_blob.pbData),
                         static_cast<std::streamsize>(out_blob.cbData));
            output.flush();
            ok = static_cast<bool>(output);
        }
    }
    if (out_blob.pbData) {
        LocalFree(out_blob.pbData);
    }
    if (ok) {
        ok = MoveFileExW(temp_path.c_str(), path.c_str(),
                         MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) !=
             0;
    }
    if (!ok) {
        std::filesystem::remove(temp_path, ec);
    }
    return ok;
}

}  // namespace fengyu
#endif

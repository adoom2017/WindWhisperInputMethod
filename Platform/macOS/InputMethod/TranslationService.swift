import Foundation
import Security
#if canImport(Translation)
import Translation
#endif

struct TranslationChoice: Equatable, Sendable {
    let text: String
    let phonetic: String?
}

struct TranslationOnlineRequestSpec: Sendable {
    let url: URL
    let headers: [(name: String, value: String)]
    let body: Data
}

enum TranslationCredentialStore {
    private static let serviceName = "com.shendongchun.inputmethod.windwhisper.translation"
    private static let accountName = "online-api-key"

    private final class InMemoryStorage: @unchecked Sendable {
        let lock = NSLock()
        var overrideKey: String?
        var useOverride = false
    }

    private static let testStorage = InMemoryStorage()

    /// Allows smoke tests to bypass the login Keychain while testing credential-gated paths.
    static func withInMemoryOverride(_ initialValue: String?, operation: () throws -> Void) rethrows {
        testStorage.lock.lock()
        let prevUse = testStorage.useOverride
        let prevKey = testStorage.overrideKey
        testStorage.useOverride = true
        testStorage.overrideKey = initialValue
        testStorage.lock.unlock()
        defer {
            testStorage.lock.lock()
            testStorage.useOverride = prevUse
            testStorage.overrideKey = prevKey
            testStorage.lock.unlock()
        }
        try operation()
    }

    static func readAPIKey() -> String {
        testStorage.lock.lock()
        let overridden = testStorage.useOverride
        let value = testStorage.overrideKey
        testStorage.lock.unlock()
        if overridden {
            return value ?? ""
        }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: accountName,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let string = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return string
    }

    @discardableResult
    static func saveAPIKey(_ apiKey: String) -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        testStorage.lock.lock()
        let overridden = testStorage.useOverride
        if overridden {
            testStorage.overrideKey = trimmed.isEmpty ? nil : trimmed
            testStorage.lock.unlock()
            return true
        }
        testStorage.lock.unlock()

        let baseQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: accountName,
        ]
        if trimmed.isEmpty {
            let status = SecItemDelete(baseQuery as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let encoded = Data(trimmed.utf8)
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData: encoded] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        var addQuery = baseQuery
        addQuery[kSecValueData] = encoded
        addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }
}

final class TranslationService: @unchecked Sendable {
    static let shared = TranslationService()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 6
        return URLSession(configuration: config)
    }()

    // MARK: - Unified Entry Point

    /// Translates `text` using Layer 2 (macOS 26+ Apple on-device offline Translation
    /// when language pack is already installed) and Layer 3 (optional user-configured
    /// online API). Offline ECDICT lookup happens synchronously on `InputSession` first.
    func translateAsync(
        text: String,
        targetLanguage: TranslationTargetLanguage,
        provider: OnlineTranslationProvider,
        endpoint: String,
        model: String,
        apiKey: String,
        allowOnline: Bool
    ) async -> [TranslationChoice] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // If online is disabled (or blocked by restricted client), try Apple's
        // on-device offline Translation framework on macOS 26+.
        if !allowOnline || provider == .none {
            if let offline = await translateWithAppleOffline(text: trimmed, targetLanguage: targetLanguage) {
                return [TranslationChoice(text: offline, phonetic: nil)]
            }
            return []
        }

        if let online = try? await translateOnline(
            text: trimmed,
            targetLanguage: targetLanguage,
            provider: provider,
            endpoint: endpoint,
            model: model,
            apiKey: apiKey
        ), !online.isEmpty {
            return online
        }

        if let fallback = await translateWithAppleOffline(text: trimmed, targetLanguage: targetLanguage) {
            return [TranslationChoice(text: fallback, phonetic: nil)]
        }
        return []
    }

    func testConnection(
        provider: OnlineTranslationProvider,
        endpoint: String,
        model: String,
        apiKey: String,
        targetLanguage: TranslationTargetLanguage
    ) async -> Result<String, Error> {
        do {
            let results = try await translateOnline(
                text: "预算",
                targetLanguage: targetLanguage,
                provider: provider,
                endpoint: endpoint,
                model: model,
                apiKey: apiKey
            )
            if let first = results.first?.text, !first.isEmpty {
                return .success(first)
            }
            return .failure(TranslationServiceError.emptyResponse)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Layer 2: Apple On-Device Offline Translation (macOS 26+)

    func translateWithAppleOffline(
        text: String,
        targetLanguage: TranslationTargetLanguage
    ) async -> String? {
#if canImport(Translation)
        if #available(macOS 26.0, *) {
            let source = Locale.Language(identifier: "zh-Hans")
            let target = Locale.Language(identifier: targetLanguage.appleLanguageIdentifier)
            let availability = LanguageAvailability()
            let status = await availability.status(from: source, to: target)
            guard status == .installed else {
                return nil
            }
            let session = TranslationSession(installedSource: source, target: target)
            guard let response = try? await session.translate(text) else {
                return nil
            }
            let cleaned = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }
#endif
        return nil
    }

    // MARK: - Layer 3: OpenAI-Compatible & DeepL / DeepLX

    static func buildOnlineRequest(
        provider: OnlineTranslationProvider,
        endpoint rawEndpoint: String,
        apiKey rawApiKey: String,
        model rawModel: String,
        text rawText: String,
        targetLanguage: TranslationTargetLanguage
    ) -> TranslationOnlineRequestSpec? {
        guard provider != .none else { return nil }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = rawApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              !endpoint.isEmpty,
              var components = URLComponents(string: endpoint),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }

        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1"

        switch provider {
        case .none:
            return nil
        case .openAI:
            if apiKey.isEmpty && !isLocalhost {
                return nil
            }
            var path = components.path
            if !path.contains("/chat/completions") {
                if path.hasSuffix("/") { path.removeLast() }
                path = path.isEmpty ? "/v1/chat/completions" : path + "/chat/completions"
                components.path = path
            }
            guard let finalURL = components.url else { return nil }

            let modelName = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedModel = modelName.isEmpty ? "gpt-4o-mini" : modelName
            let systemPrompt =
                "Translate the user's Chinese text into concise, natural \(targetLanguage.promptLanguageName). Output only the translated text (at most 3 common alternatives separated by newline if ambiguous), with no quotes or explanations."
            let payload: [String: Any] = [
                "model": resolvedModel,
                "temperature": 0,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": text],
                ],
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                return nil
            }
            var headers: [(name: String, value: String)] = [("Content-Type", "application/json")]
            if !apiKey.isEmpty {
                headers.append(("Authorization", "Bearer \(apiKey)"))
            }
            return TranslationOnlineRequestSpec(url: finalURL, headers: headers, body: body)

        case .deepL:
            let port = components.port
            let isOfficialDeepL = scheme == "https" && (port == nil || port == 443)
                && (host == "api.deepl.com" || host == "api-free.deepl.com")
            if isOfficialDeepL {
                guard !apiKey.isEmpty else { return nil }
                components.host = apiKey.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
                components.path = "/v2/translate"
                guard let finalURL = components.url else { return nil }
                let payload: [String: Any] = [
                    "text": [text],
                    "source_lang": "ZH",
                    "target_lang": targetLanguage.deepLCode,
                ]
                guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                    return nil
                }
                return TranslationOnlineRequestSpec(
                    url: finalURL,
                    headers: [
                        ("Content-Type", "application/json"),
                        ("Authorization", "DeepL-Auth-Key \(apiKey)"),
                    ],
                    body: body
                )
            }

            guard let finalURL = components.url else { return nil }
            let payload: [String: Any] = [
                "text": text,
                "source_lang": "ZH",
                "target_lang": targetLanguage.rawValue.uppercased(),
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
                return nil
            }
            var headers: [(name: String, value: String)] = [("Content-Type", "application/json")]
            if !apiKey.isEmpty {
                headers.append(("Authorization", "Bearer \(apiKey)"))
            }
            return TranslationOnlineRequestSpec(url: finalURL, headers: headers, body: body)
        }
    }

    static func parseOnlineResponse(
        provider: OnlineTranslationProvider,
        endpoint rawEndpoint: String,
        data: Data
    ) -> [TranslationChoice] {
        guard provider != .none,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return []
        }

        var results = [String]()
        func appendCleaned(_ raw: String) {
            var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count >= 2,
               (clean.hasPrefix("\"") && clean.hasSuffix("\""))
               || (clean.hasPrefix("'") && clean.hasSuffix("'"))
            {
                clean = String(clean.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !clean.isEmpty, !results.contains(clean) else { return }
            results.append(clean)
        }

        switch provider {
        case .none:
            break
        case .openAI:
            if let choices = json["choices"] as? [[String: Any]],
               let first = choices.first,
               let message = first["message"] as? [String: Any],
               let content = message["content"] as? String
            {
                for rawLine in content.components(separatedBy: .newlines) {
                    var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.count > 2, let ch = line.first, ch.isNumber {
                        let second = line[line.index(after: line.startIndex)]
                        if second == "." || second == ")" {
                            line = String(line.dropFirst(2))
                        }
                    } else if line.hasPrefix("- ") {
                        line = String(line.dropFirst(2))
                    }
                    appendCleaned(line)
                    if results.count >= 5 { break }
                }
            }
        case .deepL:
            let trimmedEndpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let comp = URLComponents(string: trimmedEndpoint)
            let host = comp?.host?.lowercased() ?? ""
            let isOfficial = comp?.scheme?.lowercased() == "https"
                && (comp?.port == nil || comp?.port == 443)
                && (host == "api.deepl.com" || host == "api-free.deepl.com")
            if isOfficial {
                if let translations = json["translations"] as? [[String: Any]],
                   let first = translations.first,
                   let text = first["text"] as? String
                {
                    appendCleaned(text)
                }
            } else {
                if let main = json["data"] as? String {
                    appendCleaned(main)
                }
                if let alternatives = json["alternatives"] as? [String] {
                    for alt in alternatives {
                        appendCleaned(alt)
                        if results.count >= 5 { break }
                    }
                }
            }
        }
        return results.map { TranslationChoice(text: $0, phonetic: nil) }
    }

    private func translateOnline(
        text: String,
        targetLanguage: TranslationTargetLanguage,
        provider: OnlineTranslationProvider,
        endpoint: String,
        model: String,
        apiKey: String
    ) async throws -> [TranslationChoice] {
        guard let spec = Self.buildOnlineRequest(
            provider: provider,
            endpoint: endpoint,
            apiKey: apiKey,
            model: model,
            text: text,
            targetLanguage: targetLanguage
        ) else {
            throw TranslationServiceError.invalidConfiguration
        }

        var request = URLRequest(url: spec.url)
        request.httpMethod = "POST"
        request.httpBody = spec.body
        for (name, value) in spec.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationServiceError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw TranslationServiceError.httpStatus(http.statusCode)
        }
        return Self.parseOnlineResponse(provider: provider, endpoint: endpoint, data: data)
    }
}

enum TranslationServiceError: Error, LocalizedError {
    case invalidConfiguration
    case invalidResponse
    case emptyResponse
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "请检查接口地址与 API Key 是否填写完整。"
        case .invalidResponse:
            "翻译服务返回了无效响应。"
        case .emptyResponse:
            "未获取到翻译结果。"
        case .httpStatus(let code):
            "请求失败（HTTP \(code)）。"
        }
    }
}

import Foundation

enum TranslationSmokeTest {
    static func run(arguments: [String]) -> Int32 {
        _ = arguments
        do {
            try verifyOfflineGlossaryAndOptions()
            print("translationOfflineGlossary=passed")
            try verifyOnlineProtocolBuilders()
            print("translationOnlineProtocol=passed")
            try verifyCredentialStore()
            print("translationCredentialStore=passed")
            return EXIT_SUCCESS
        } catch {
            fputs("windwhisper translation-smoke: \(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    private static func verifyOfflineGlossaryAndOptions() throws {
        guard let resources = Bundle.main.resourceURL else {
            throw InputEngineError.missingBundledData
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("windwhisper-TranslationSmoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let service = try InputService(paths: .temporary(root: root, sharedData: resources), minLogLevel: 2)
        let session = try service.makeSession()
        guard session.selectSchema(identifier: FengYuSchema.fullPinyin.rawValue),
              session.simulate(sequence: "yusuan")
        else {
            throw InputEngineError.smokeAssertion("could not type fullPinyin yusuan")
        }

        // Offline gloss is OFF by default.
        let defaultSnap = try session.readSnapshot()
        guard defaultSnap.menu.candidates.first?.text == "预算",
              defaultSnap.menu.candidates.first?.comment == nil
        else {
            throw InputEngineError.smokeAssertion("english gloss was unexpectedly shown by default")
        }

        // Enabling gloss attaches English meaning.
        guard session.setOption("show_english_gloss", enabled: true) else {
            throw InputEngineError.smokeAssertion("show_english_gloss option unavailable")
        }
        let glossSnap = try session.readSnapshot()
        guard glossSnap.menu.candidates.first?.comment == "budget" else {
            throw InputEngineError.smokeAssertion("expected budget gloss, got \(String(describing: glossSnap.menu.candidates.first?.comment))")
        }

        // Enabling phonetic appends IPA.
        guard session.setOption("show_phonetic", enabled: true) else {
            throw InputEngineError.smokeAssertion("show_phonetic option unavailable")
        }
        let ipaSnap = try session.readSnapshot()
        guard let ipaComment = ipaSnap.menu.candidates.first?.comment,
              ipaComment.hasPrefix("budget /")
        else {
            throw InputEngineError.smokeAssertion("expected budget IPA gloss, got \(String(describing: ipaSnap.menu.candidates.first?.comment))")
        }

        // Lookup supports Traditional Chinese normalization too.
        let tradItems = session.lookupOfflineTranslations(for: "預算")
        guard tradItems.first?.text == "budget" else {
            throw InputEngineError.smokeAssertion("traditional lookup failed: \(tradItems)")
        }
        guard let target = session.highlightedCandidateForTranslation(),
              target.sourceText == "预算",
              target.displayText == "预算"
        else {
            throw InputEngineError.smokeAssertion("highlightedCandidateForTranslation returned wrong target")
        }
    }

    private static func verifyOnlineProtocolBuilders() throws {
        // Disabled provider never builds requests.
        guard TranslationService.buildOnlineRequest(
            provider: .none,
            endpoint: "https://api.openai.com/v1",
            apiKey: "key",
            model: "gpt-4o-mini",
            text: "预算",
            targetLanguage: .en
        ) == nil else {
            throw InputEngineError.smokeAssertion("disabled provider produced a request")
        }

        // Remote OpenAI requires an API key; localhost Ollama does not.
        guard TranslationService.buildOnlineRequest(
            provider: .openAI,
            endpoint: "https://api.openai.com/v1",
            apiKey: "",
            model: "gpt-4o-mini",
            text: "预算",
            targetLanguage: .en
        ) == nil else {
            throw InputEngineError.smokeAssertion("remote OpenAI built request without API key")
        }

        guard let ollamaReq = TranslationService.buildOnlineRequest(
            provider: .openAI,
            endpoint: "http://127.0.0.1:11434/v1",
            apiKey: "",
            model: "qwen2.5",
            text: "预算",
            targetLanguage: .en
        ), ollamaReq.url.absoluteString == "http://127.0.0.1:11434/v1/chat/completions"
        else {
            throw InputEngineError.smokeAssertion("localhost Ollama OpenAI request builder failed")
        }

        // Official DeepL `:fx` routes to api-free.deepl.com/v2/translate with DeepL-Auth-Key.
        guard let deeplReq = TranslationService.buildOnlineRequest(
            provider: .deepL,
            endpoint: "https://api.deepl.com",
            apiKey: "synthetic:fx",
            model: "",
            text: "预算",
            targetLanguage: .en
        ), deeplReq.url.absoluteString == "https://api-free.deepl.com/v2/translate",
              deeplReq.headers.contains(where: { $0.name == "Authorization" && $0.value == "DeepL-Auth-Key synthetic:fx" })
        else {
            throw InputEngineError.smokeAssertion("DeepL Free :fx routing failed")
        }

        let openAIJson = #"{"choices":[{"message":{"content":"1. budget\n2. estimate"}}]}"#.data(using: .utf8)!
        let parsedOpenAI = TranslationService.parseOnlineResponse(
            provider: .openAI,
            endpoint: "https://api.openai.com/v1",
            data: openAIJson
        )
        guard parsedOpenAI.map(\.text) == ["budget", "estimate"] else {
            throw InputEngineError.smokeAssertion("OpenAI response parser failed: \(parsedOpenAI)")
        }

        let deepLXJson = #"{"code":200,"data":"budget","alternatives":["estimate"]}"#.data(using: .utf8)!
        let parsedDeepLX = TranslationService.parseOnlineResponse(
            provider: .deepL,
            endpoint: "http://127.0.0.1:1188/translate",
            data: deepLXJson
        )
        guard parsedDeepLX.map(\.text) == ["budget", "estimate"] else {
            throw InputEngineError.smokeAssertion("DeepLX response parser failed: \(parsedDeepLX)")
        }
    }

    private static func verifyCredentialStore() throws {
        try TranslationCredentialStore.withInMemoryOverride(nil) {
            guard TranslationCredentialStore.readAPIKey().isEmpty else {
                throw InputEngineError.smokeAssertion("initial in-memory credential should be empty")
            }
            guard TranslationCredentialStore.saveAPIKey("  test-secret-key  "),
                  TranslationCredentialStore.readAPIKey() == "test-secret-key"
            else {
                throw InputEngineError.smokeAssertion("in-memory credential save/read mismatch")
            }
            guard TranslationCredentialStore.saveAPIKey(""),
                  TranslationCredentialStore.readAPIKey().isEmpty
            else {
                throw InputEngineError.smokeAssertion("in-memory credential clear failed")
            }
        }
    }
}

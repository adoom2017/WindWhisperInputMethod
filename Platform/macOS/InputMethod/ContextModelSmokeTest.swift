import AppKit
import Foundation

enum ContextModelSmokeTest {
    static func run(arguments: [String]) -> Int32 {
        do {
            try verifyModelInference()
            print("contextModelInference=passed")
            try verifyPrivacyGuards()
            print("contextPrivacyGuards=passed")
            try verifySessionIntegration(arguments: arguments)
            print("contextSessionIntegration=passed")
            return EXIT_SUCCESS
        } catch {
            fputs("windwhisper context-model-smoke: \(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    private static func verifyModelInference() throws {
        guard ContextModelManager.shared.ensureLoadedSync() else {
            throw InputEngineError.smokeAssertion(
                "ContextModel failed to load: \(ContextModelManager.shared.loadErrorDescription ?? "unknown")"
            )
        }

        let parkScores = ContextModelManager.shared.scoreCandidatesSync(
            context: "今天天气很好，我们去公园",
            syllables: ["san", "bu"],
            candidates: ["散布", "三部", "散步"],
            isTraditional: false
        )
        guard parkScores?.first?.text == "散步" else {
            throw InputEngineError.smokeAssertion("choose did not rank 散步 first: \(String(describing: parkScores))")
        }

        let powerScores = ContextModelManager.shared.scoreCandidatesSync(
            context: "他手里握着很大的",
            syllables: ["quan", "li"],
            candidates: ["权利", "全力", "权力"],
            isTraditional: false
        )
        guard powerScores?.first?.text == "权力" else {
            throw InputEngineError.smokeAssertion("choose did not rank 权力 first: \(String(describing: powerScores))")
        }

        let rightScores = ContextModelManager.shared.scoreCandidatesSync(
            context: "公民享有的合法",
            syllables: ["quan", "li"],
            candidates: ["权力", "全力", "权利"],
            isTraditional: false
        )
        guard rightScores?.first?.text == "权利" else {
            throw InputEngineError.smokeAssertion("choose did not rank 权利 first: \(String(describing: rightScores))")
        }

        let composed = ContextModelManager.shared.composeSync(
            context: "今天天气很好，我们",
            units: [("f", "qu"), ("f", "gong"), ("f", "yuan"), ("f", "san"), ("f", "bu")],
            isTraditional: false,
            maxResults: 5,
            beamSize: 8
        )
        guard composed?.first?.text == "去公园散步" else {
            throw InputEngineError.smokeAssertion("compose did not produce 去公园散步: \(String(describing: composed))")
        }

        let rawNext = ContextModelManager.shared.nextWordsSync(
            left: "今天天气很好，我们一起去",
            right: nil,
            isTraditional: false,
            includeMarks: true,
            maxResults: 5,
            beamSize: 8,
            minChars: 1
        )
        guard let rawNext, !rawNext.isEmpty else {
            throw InputEngineError.smokeAssertion("next_words returned no predictions")
        }
        let filtered = ContextModelManager.filterPredictions(rawNext, usesASCIIPunctuation: false)
        guard !filtered.isEmpty else {
            throw InputEngineError.smokeAssertion("next_words filtered out all predictions")
        }

        let markNext = ContextModelManager.shared.nextWordsSync(
            left: "你吃饭了吗",
            right: nil,
            isTraditional: false,
            includeMarks: true,
            maxResults: 5,
            beamSize: 8,
            minChars: 1
        )
        guard let markNext, markNext.contains(where: { $0.text == "？" || $0.text == "！" || $0.text == "，" }) else {
            throw InputEngineError.smokeAssertion("next_words did not offer punctuation marks: \(String(describing: markNext))")
        }
    }

    private static func verifyPrivacyGuards() throws {
        guard ContextReader.isRestrictedClient(bundleIdentifier: "com.apple.Terminal", isSecureInput: false),
              ContextReader.isRestrictedClient(bundleIdentifier: "com.mitchellh.ghostty", isSecureInput: false),
              ContextReader.isRestrictedClient(bundleIdentifier: "com.example.App", isSecureInput: true),
              !ContextReader.isRestrictedClient(bundleIdentifier: "com.apple.TextEdit", isSecureInput: false)
        else {
            throw InputEngineError.smokeAssertion("privacy client guard check failed")
        }

        let reader = ContextReader()
        reader.recordCommittedText("今天天气很好，")
        guard reader.currentFallbackContext() == "今天天气很好，" else {
            throw InputEngineError.smokeAssertion("fallback context did not retain committed text")
        }
        reader.resetFallbackContext()
        guard reader.currentFallbackContext().isEmpty else {
            throw InputEngineError.smokeAssertion("fallback context was not cleared on reset")
        }
    }

    private static func verifySessionIntegration(arguments: [String]) throws {
        guard let resources = Bundle.main.resourceURL else {
            throw InputEngineError.missingBundledData
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("windwhisper-ContextSmoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let service = try InputService(paths: .temporary(root: root, sharedData: resources), minLogLevel: 2)
        let session = try service.makeSession()
        guard session.selectSchema(identifier: FengYuSchema.flypyPhonetic.rawValue),
              session.simulate(sequence: "qugsyrsjbu")
        else {
            throw InputEngineError.smokeAssertion("could not type flypyPhonetic sequence")
        }

        let info = session.compositionContextInfo()
        guard info.pinyinUnits.count == 5,
              info.pinyinUnits.map(\.syllable) == ["qu", "gong", "yuan", "san", "bu"]
        else {
            throw InputEngineError.smokeAssertion("unexpected flypyPhonetic units: \(info.pinyinUnits)")
        }
        guard session.applyContextualRecommendation(
            text: "去公园散步",
            insertIfMissing: true,
            expectedGeneration: info.queryGeneration
        ) else {
            throw InputEngineError.smokeAssertion("failed to apply contextual recommendation")
        }

        let snapshot = try session.readSnapshot()
        guard snapshot.menu.candidates.first?.text == "去公园散步",
              snapshot.menu.candidates.first?.isRecommended == true
        else {
            throw InputEngineError.smokeAssertion("recommended candidate was not placed first with flag")
        }

        let predictionMenu = MenuSnapshot(
            pageSize: 3,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: -1,
            candidates: [
                CandidateSnapshot(text: "的", comment: nil),
                CandidateSnapshot(text: "吃饭", comment: nil),
                CandidateSnapshot(text: "？", comment: nil),
            ],
            isPredictionMode: true
        )
        let predictionModel = CandidateWindowModel(menu: predictionMenu)
        guard predictionModel.isPredictionMode, predictionModel.highlightedIndex == -1 else {
            throw InputEngineError.smokeAssertion("prediction mode did not preserve unhighlighted state")
        }
        _ = arguments
    }
}

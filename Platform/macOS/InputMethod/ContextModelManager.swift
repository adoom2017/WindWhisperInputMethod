import Foundation
import OSLog

/// Hosts the bundled CPU-only Laya E15M ONNX model (`fy_context_model`) behind
/// an isolated serial queue so model loading and decoding never block typing.
final class ContextModelManager: @unchecked Sendable {
    static let shared = ContextModelManager()

    struct RerankResult: Equatable, Sendable {
        let topCandidate: String
        let promoted: Bool
        let isRecommended: Bool
    }

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? InputSourceMetadata.bundleIdentifier,
        category: "ContextModel"
    )
    private let queue = DispatchQueue(
        label: "com.windwhisper.contextModel",
        qos: .userInitiated
    )
    private let lock = NSLock()
    private var modelHandle: OpaquePointer?
    private var loadAttempted = false
    private var lastLoadError: String?
    private var pendingCompositionWorkItem: DispatchWorkItem?
    private var pendingPredictionWorkItem: DispatchWorkItem?
    private var latestCompositionGeneration: UInt64 = 0
    private var latestPredictionGeneration: UInt64 = 0

    deinit {
        if let modelHandle {
            fy_context_model_destroy(modelHandle)
        }
    }

    static func resolveResourcePaths(bundle: Bundle = .main) -> (modelDir: String, ortLibPath: String)? {
        let fileManager = FileManager.default
        let candidateModelDirs: [URL?] = [
            bundle.resourceURL?.appendingPathComponent("ContextModel", isDirectory: true),
            bundle.bundleURL.appendingPathComponent("Contents/Resources/ContextModel", isDirectory: true),
        ]
        let candidateOrtPaths: [URL?] = [
            bundle.privateFrameworksURL?.appendingPathComponent("libonnxruntime.dylib"),
            bundle.bundleURL.appendingPathComponent("Contents/Frameworks/libonnxruntime.dylib"),
            bundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("Vendor/onnxruntime/lib/libonnxruntime.dylib"),
        ]

        let modelDir = candidateModelDirs.compactMap { $0 }.first { dir in
            fileManager.fileExists(atPath: dir.appendingPathComponent("laya.mini.w4.onnx").path)
        }
        let ortLib = candidateOrtPaths.compactMap { $0 }.first { file in
            fileManager.fileExists(atPath: file.path)
        }
        guard let modelDir, let ortLib else {
            return nil
        }
        return (modelDir.path, ortLib.path)
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return modelHandle != nil
    }

    var loadErrorDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastLoadError
    }

    func warmUpIfEnabled() {
        let settings = FengYuSettingsStore.shared.snapshot
        guard settings.contextRecommendationEnabled
            || settings.contextSentenceCompositionEnabled
            || settings.contextNextWordPredictionEnabled
        else {
            return
        }
        queue.async { [weak self] in
            _ = self?.ensureLoaded()
        }
    }

    @discardableResult
    func ensureLoadedSync() -> Bool {
        queue.sync {
            ensureLoaded() != nil
        }
    }

    private func ensureLoaded() -> OpaquePointer? {
        lock.lock()
        if let handle = modelHandle {
            lock.unlock()
            return handle
        }
        if loadAttempted {
            lock.unlock()
            return nil
        }
        loadAttempted = true
        lock.unlock()

        guard let paths = Self.resolveResourcePaths() else {
            lock.lock()
            lastLoadError = "ContextModel resources or libonnxruntime.dylib not found in bundle."
            lock.unlock()
            logger.notice("ContextModel resources unavailable; offline AI features disabled.")
            return nil
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        // Single-threaded execution avoids thread-pool contention and spin-wait
        // overhead on this compact 256-dim model, cutting CPU time by ~4-6x.
        let threads = 1
        let created = paths.modelDir.withCString { modelPtr in
            paths.ortLibPath.withCString { ortPtr in
                fy_context_model_create(modelPtr, ortPtr, Int32(threads), &errorBuffer, errorBuffer.count)
            }
        }

        lock.lock()
        defer { lock.unlock() }
        if let created {
            modelHandle = created
            lastLoadError = nil
            logger.notice("ContextModel ready (CPU threads=\(threads, privacy: .public))")
            return created
        } else {
            let errLen = errorBuffer.prefix { $0 != 0 }.count
            let bytes = errorBuffer.prefix(errLen).map { UInt8(bitPattern: $0) }
            let message = String(decoding: bytes, as: UTF8.self)
            lastLoadError = message.isEmpty ? "Unknown error loading ContextModel" : message
            logger.error("ContextModel failed to load: \(self.lastLoadError ?? "", privacy: .public)")
            return nil
        }
    }

    /// Synchronously reranks homophone/same-length candidates if the model is
    /// already warm in memory. Only inspects candidates when context is helpful.
    func rerankIfLoaded(
        context: String,
        syllables: [String],
        candidates: [String],
        isTraditional: Bool
    ) -> RerankResult? {
        guard candidates.count >= 2 else { return nil }
        lock.lock()
        let handle = modelHandle
        lock.unlock()
        guard let handle else { return nil }

        return scoreCandidates(
            handle: handle,
            context: context,
            syllables: syllables,
            candidates: candidates,
            isTraditional: isTraditional
        )
    }

    /// Synchronously loads (if needed) and scores candidates — used in smoke tests
    /// and deterministic evaluation.
    func scoreCandidatesSync(
        context: String,
        syllables: [String],
        candidates: [String],
        isTraditional: Bool
    ) -> [(text: String, score: Float)]? {
        guard !candidates.isEmpty else { return nil }
        return queue.sync {
            guard let handle = ensureLoaded() else { return nil }
            guard let scores = runChoose(
                handle: handle,
                context: context,
                syllables: syllables,
                candidates: candidates,
                isTraditional: isTraditional
            ) else {
                return nil
            }
            return zip(candidates, scores)
                .map { (text: $0.0, score: $0.1) }
                .sorted { $0.score > $1.score }
        }
    }

    func composeSync(
        context: String,
        units: [(kind: String, syllable: String)],
        isTraditional: Bool,
        maxResults: Int = 5,
        beamSize: Int = 8
    ) -> [(text: String, score: Float)]? {
        guard !units.isEmpty else { return nil }
        return queue.sync {
            guard let handle = ensureLoaded() else { return nil }
            return runCompose(
                handle: handle,
                context: context,
                units: units,
                isTraditional: isTraditional,
                maxResults: maxResults,
                beamSize: beamSize
            )
        }
    }

    func nextWordsSync(
        left: String,
        right: String? = nil,
        isTraditional: Bool = false,
        includeMarks: Bool = true,
        maxResults: Int = 5,
        beamSize: Int = 8,
        minChars: Int = 1
    ) -> [(text: String, prob: Float)]? {
        guard !left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return queue.sync {
            guard let handle = ensureLoaded() else { return nil }
            return runNextWords(
                handle: handle,
                left: left,
                right: right,
                isTraditional: isTraditional,
                includeMarks: includeMarks,
                maxResults: maxResults,
                beamSize: beamSize,
                minChars: minChars
            )
        }
    }

    func scheduleComposition(
        context: String,
        units: [(kind: String, syllable: String)],
        isTraditional: Bool,
        generation: UInt64,
        delayMilliseconds: Int = 60,
        completion: @escaping @Sendable ([(text: String, score: Float)]?) -> Void
    ) {
        cancelComposition()
        guard units.count >= 3, units.count <= 24 else { return }

        lock.lock()
        latestCompositionGeneration = generation
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.latestCompositionGeneration == generation
            self.lock.unlock()
            guard stillCurrent, let handle = self.ensureLoaded() else { return }
            let composed = self.runCompose(
                handle: handle,
                context: context,
                units: units,
                isTraditional: isTraditional,
                maxResults: 3,
                beamSize: 8
            )
            self.lock.lock()
            let matchesAfter = self.latestCompositionGeneration == generation
            self.lock.unlock()
            guard matchesAfter else { return }
            completion(composed)
        }
        pendingCompositionWorkItem = workItem
        lock.unlock()

        queue.asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds), execute: workItem)
    }

    func cancelComposition() {
        lock.lock()
        latestCompositionGeneration &+= 1
        pendingCompositionWorkItem?.cancel()
        pendingCompositionWorkItem = nil
        lock.unlock()
    }

    func scheduleNextWords(
        left: String,
        right: String?,
        isTraditional: Bool,
        usesASCIIPunctuation: Bool,
        generation: UInt64,
        completion: @escaping @Sendable ([String]) -> Void
    ) {
        cancelNextWords()
        let trimmed = left.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        lock.lock()
        latestPredictionGeneration = generation
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.latestPredictionGeneration == generation
            self.lock.unlock()
            guard stillCurrent, let handle = self.ensureLoaded() else { return }
            guard let raw = self.runNextWords(
                handle: handle,
                left: left,
                right: right,
                isTraditional: isTraditional,
                includeMarks: true,
                maxResults: 6,
                beamSize: 8,
                minChars: 1
            ) else {
                return
            }
            let filtered = Self.filterPredictions(
                raw,
                usesASCIIPunctuation: usesASCIIPunctuation,
                limit: 5
            )
            self.lock.lock()
            let matchesAfter = self.latestPredictionGeneration == generation
            self.lock.unlock()
            guard matchesAfter else { return }
            completion(filtered)
        }
        pendingPredictionWorkItem = workItem
        lock.unlock()

        queue.async(execute: workItem)
    }

    func cancelNextWords() {
        lock.lock()
        latestPredictionGeneration &+= 1
        pendingPredictionWorkItem?.cancel()
        pendingPredictionWorkItem = nil
        lock.unlock()
    }

    // MARK: - Scoring Helpers

    static func filterPredictions(
        _ raw: [(text: String, prob: Float)],
        usesASCIIPunctuation: Bool,
        limit: Int = 5
    ) -> [String] {
        guard let bestProb = raw.first?.prob, bestProb >= 0.005 else {
            return []
        }
        let threshold = max(0.005, bestProb * 0.05)
        var results = [String]()
        var markCount = 0
        for item in raw where item.prob >= threshold {
            let isMark = item.text.count == 1 && !item.text.unicodeScalars.contains {
                CharacterSet.alphanumerics.contains($0)
                    || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
            }
            if isMark {
                if markCount >= 1 { continue }
                markCount += 1
                results.append(usesASCIIPunctuation ? mapToASCIIPunctuation(item.text) : item.text)
            } else {
                results.append(item.text)
            }
            if results.count >= limit { break }
        }
        return results
    }

    private static func mapToASCIIPunctuation(_ mark: String) -> String {
        switch mark {
        case "，": ","
        case "。": "."
        case "？": "?"
        case "！": "!"
        case "：": ":"
        case "；": ";"
        case "（": "("
        case "）": ")"
        default: mark
        }
    }

    private func scoreCandidates(
        handle: OpaquePointer,
        context: String,
        syllables: [String],
        candidates: [String],
        isTraditional: Bool
    ) -> RerankResult? {
        guard let first = candidates.first else { return nil }
        let targetLength = first.count
        let pool: [String]
        if !syllables.isEmpty {
            pool = Array(candidates.filter { $0.count == targetLength }.prefix(10))
        } else {
            pool = Array(candidates.prefix(8))
        }
        guard pool.count >= 2, pool.first == first else {
            return nil
        }
        guard let scores = runChoose(
            handle: handle,
            context: context,
            syllables: syllables,
            candidates: pool,
            isTraditional: isTraditional
        ), scores.count == pool.count else {
            return nil
        }

        var bestIndex = 0
        for idx in 1..<scores.count where scores[idx] > scores[bestIndex] {
            bestIndex = idx
        }
        let baselineScore = scores[0]
        if bestIndex != 0 {
            let margin = scores[bestIndex] - baselineScore
            if margin >= 0.35 {
                return RerankResult(
                    topCandidate: pool[bestIndex],
                    promoted: true,
                    isRecommended: true
                )
            }
            return nil
        }

        let secondBest = scores.dropFirst().max() ?? -Float.infinity
        if baselineScore - secondBest >= 0.45 {
            return RerankResult(
                topCandidate: first,
                promoted: false,
                isRecommended: true
            )
        }
        return nil
    }

    private func runChoose(
        handle: OpaquePointer,
        context: String,
        syllables: [String],
        candidates: [String],
        isTraditional: Bool
    ) -> [Float]? {
        var scores = [Float](repeating: 0, count: candidates.count)
        let rc = withCStringArray(syllables) { sylPtrs in
            withCStringArray(candidates) { candPtrs in
                context.withCString { ctxPtr in
                    fy_context_model_choose(
                        handle,
                        ctxPtr,
                        sylPtrs,
                        syllables.count,
                        candPtrs,
                        candidates.count,
                        isTraditional ? 1 : 0,
                        &scores
                    )
                }
            }
        }
        return rc == 0 ? scores : nil
    }

    private func runCompose(
        handle: OpaquePointer,
        context: String,
        units: [(kind: String, syllable: String)],
        isTraditional: Bool,
        maxResults: Int,
        beamSize: Int
    ) -> [(text: String, score: Float)]? {
        let specs = units.map { "\($0.kind):\($0.syllable)" }
        let cap = max(1, maxResults)
        var outPtrs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: cap)
        var outScores = [Float](repeating: 0, count: cap)
        var outCount = 0

        let rc = withCStringArray(specs) { unitPtrs in
            context.withCString { ctxPtr in
                fy_context_model_compose(
                    handle,
                    ctxPtr,
                    unitPtrs,
                    specs.count,
                    isTraditional ? 1 : 0,
                    Int32(cap),
                    Int32(beamSize),
                    &outPtrs,
                    &outScores,
                    &outCount
                )
            }
        }
        defer { fy_context_model_free_strings(&outPtrs, outCount) }
        guard rc == 0, outCount > 0 else { return nil }

        var results = [(text: String, score: Float)]()
        for idx in 0..<outCount {
            if let ptr = outPtrs[idx] {
                results.append((String(cString: ptr), outScores[idx]))
            }
        }
        return results
    }

    private func runNextWords(
        handle: OpaquePointer,
        left: String,
        right: String?,
        isTraditional: Bool,
        includeMarks: Bool,
        maxResults: Int,
        beamSize: Int,
        minChars: Int
    ) -> [(text: String, prob: Float)]? {
        let cap = max(1, maxResults)
        var outPtrs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: cap)
        var outLogProbs = [Float](repeating: -Float.infinity, count: cap)
        var outCount = 0

        let rc: Int32 = left.withCString { leftPtr in
            if let right, !right.isEmpty {
                return right.withCString { rightPtr in
                    fy_context_model_next_words(
                        handle,
                        leftPtr,
                        rightPtr,
                        Int32(cap),
                        Int32(beamSize),
                        Int32(minChars),
                        includeMarks ? 1 : 0,
                        &outPtrs,
                        &outLogProbs,
                        &outCount
                    )
                }
            }
            return fy_context_model_next_words(
                handle,
                leftPtr,
                nil,
                Int32(cap),
                Int32(beamSize),
                Int32(minChars),
                includeMarks ? 1 : 0,
                &outPtrs,
                &outLogProbs,
                &outCount
            )
        }
        defer { fy_context_model_free_strings(&outPtrs, outCount) }
        guard rc == 0, outCount > 0 else { return nil }

        var results = [(text: String, prob: Float)]()
        for idx in 0..<outCount {
            if let ptr = outPtrs[idx] {
                var word = String(cString: ptr)
                if isTraditional,
                   let converted = word.applyingTransform(
                       StringTransform(rawValue: "Hans-Hant"),
                       reverse: false
                   )
                {
                    word = converted
                }
                results.append((word, expf(outLogProbs[idx])))
            }
        }
        return results
    }

    private func withCStringArray<Result>(
        _ strings: [String],
        body: (UnsafePointer<UnsafePointer<CChar>?>?) -> Result
    ) -> Result {
        if strings.isEmpty {
            return body(nil)
        }
        var cStrings = strings.map { strdup($0) }
        defer {
            for ptr in cStrings {
                free(ptr)
            }
        }
        let constPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
        return constPtrs.withUnsafeBufferPointer { buffer in
            body(buffer.baseAddress)
        }
    }
}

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
    private static let idleUnloadSeconds: TimeInterval = 300

    private let lock = NSLock()
    private var modelHandle: OpaquePointer?
    private var enabled = true
    private var loadAttempted = false
    private var lastLoadError: String?
    private var pendingRerankWorkItem: DispatchWorkItem?
    private var pendingCompositionWorkItem: DispatchWorkItem?
    private var pendingPredictionWorkItem: DispatchWorkItem?
    private var rerankToken: UInt64 = 0
    private var compositionToken: UInt64 = 0
    private var predictionToken: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    private init() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.unloadOnQueue(reason: "system memory pressure")
        }
        source.resume()
        memoryPressureSource = source
    }

    deinit {
        idleTimer?.cancel()
        memoryPressureSource?.cancel()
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
        let shouldEnable = settings.contextRecommendationEnabled
            || settings.contextSentenceCompositionEnabled
            || settings.contextNextWordPredictionEnabled
        setEnabled(shouldEnable)
        guard shouldEnable else {
            return
        }
        queue.async { [weak self] in
            _ = self?.ensureLoaded()
        }
    }

    func setEnabled(_ isEnabled: Bool) {
        var handleToCancel: OpaquePointer?
        var shouldUnload = false
        lock.lock()
        let wasEnabled = enabled
        enabled = isEnabled
        if isEnabled && !wasEnabled {
            // Allow fresh load attempts if resources were fixed or re-enabled.
            loadAttempted = false
        } else if !isEnabled {
            rerankToken &+= 1
            compositionToken &+= 1
            predictionToken &+= 1
            pendingRerankWorkItem?.cancel()
            pendingRerankWorkItem = nil
            pendingCompositionWorkItem?.cancel()
            pendingCompositionWorkItem = nil
            pendingPredictionWorkItem?.cancel()
            pendingPredictionWorkItem = nil
            handleToCancel = modelHandle
            shouldUnload = modelHandle != nil
        }
        if let handleToCancel {
            fy_context_model_cancel(handleToCancel)
        }
        lock.unlock()

        if shouldUnload {
            queue.async { [weak self] in
                self?.unloadOnQueue(reason: "all offline AI settings disabled")
            }
        }
    }

    @discardableResult
    func ensureLoadedSync() -> Bool {
        queue.sync {
            ensureLoaded(forceEvenIfDisabled: true) != nil
        }
    }

    private func unloadOnQueue(reason: String) {
        idleTimer?.cancel()
        idleTimer = nil
        lock.lock()
        let handleToDestroy = modelHandle
        modelHandle = nil
        loadAttempted = false
        lock.unlock()
        if let handleToDestroy {
            fy_context_model_destroy(handleToDestroy)
            logger.notice("ContextModel unloaded (\(reason, privacy: .public))")
        }
    }

    private func resetIdleTimerOnQueue() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.idleUnloadSeconds)
        timer.setEventHandler { [weak self] in
            self?.unloadOnQueue(reason: "idle timeout")
        }
        timer.resume()
        idleTimer = timer
    }

    private func ensureLoaded(forceEvenIfDisabled: Bool = false) -> OpaquePointer? {
        lock.lock()
        if !enabled && !forceEvenIfDisabled {
            lock.unlock()
            return nil
        }
        if let handle = modelHandle {
            lock.unlock()
            resetIdleTimerOnQueue()
            return handle
        }
        if loadAttempted {
            lock.unlock()
            return nil
        }
        loadAttempted = true
        lock.unlock()

        if #available(macOS 13.4, *) {
            // Bundled libonnxruntime 1.23.2 targets macOS 13.4+.
        } else {
            lock.lock()
            lastLoadError = "ContextModel requires macOS 13.4 or later."
            lock.unlock()
            return nil
        }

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
        if let created {
            modelHandle = created
            lastLoadError = nil
            lock.unlock()
            resetIdleTimerOnQueue()
            logger.notice("ContextModel ready (CPU threads=\(threads, privacy: .public))")
            return created
        } else {
            let errLen = errorBuffer.prefix { $0 != 0 }.count
            let bytes = errorBuffer.prefix(errLen).map { UInt8(bitPattern: $0) }
            let message = String(decoding: bytes, as: UTF8.self)
            lastLoadError = message.isEmpty ? "Unknown error loading ContextModel" : message
            lock.unlock()
            logger.error("ContextModel failed to load: \(self.lastLoadError ?? "", privacy: .public)")
            return nil
        }
    }

    /// Asynchronously reranks homophone/same-length candidates on the isolated
    /// background queue so keystrokes never block the IMKit main thread.
    func scheduleRerank(
        context: String,
        syllables: [String],
        candidates: [String],
        isTraditional: Bool,
        completion: @escaping @Sendable (RerankResult?) -> Void
    ) {
        cancelRerank()
        guard candidates.count >= 2,
              !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return
        }

        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }
        rerankToken &+= 1
        let expectedToken = rerankToken
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.rerankToken == expectedToken && self.enabled
            self.lock.unlock()
            guard stillCurrent, let handle = self.ensureLoaded() else { return }
            let result = self.scoreCandidates(
                handle: handle,
                context: context,
                syllables: syllables,
                candidates: candidates,
                isTraditional: isTraditional
            )
            self.resetIdleTimerOnQueue()
            self.lock.lock()
            let matchesAfter = self.rerankToken == expectedToken && self.enabled
            self.lock.unlock()
            guard matchesAfter else { return }
            completion(result)
        }
        pendingRerankWorkItem = workItem
        lock.unlock()

        queue.async(execute: workItem)
    }

    func cancelRerank() {
        lock.lock()
        rerankToken &+= 1
        pendingRerankWorkItem?.cancel()
        pendingRerankWorkItem = nil
        if let modelHandle {
            fy_context_model_cancel(modelHandle)
        }
        lock.unlock()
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
            guard let handle = ensureLoaded(forceEvenIfDisabled: true) else { return nil }
            guard let scores = runChoose(
                handle: handle,
                context: context,
                syllables: syllables,
                candidates: candidates,
                isTraditional: isTraditional
            ) else {
                return nil
            }
            resetIdleTimerOnQueue()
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
            guard let handle = ensureLoaded(forceEvenIfDisabled: true) else { return nil }
            let result = runCompose(
                handle: handle,
                context: context,
                units: units,
                isTraditional: isTraditional,
                maxResults: maxResults,
                beamSize: beamSize
            )
            resetIdleTimerOnQueue()
            return result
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
            guard let handle = ensureLoaded(forceEvenIfDisabled: true) else { return nil }
            let result = runNextWords(
                handle: handle,
                left: left,
                right: right,
                isTraditional: isTraditional,
                includeMarks: includeMarks,
                maxResults: maxResults,
                beamSize: beamSize,
                minChars: minChars
            )
            resetIdleTimerOnQueue()
            return result
        }
    }

    func scheduleComposition(
        context: String,
        units: [(kind: String, syllable: String)],
        isTraditional: Bool,
        delayMilliseconds: Int = 60,
        completion: @escaping @Sendable ([(text: String, score: Float)]?) -> Void
    ) {
        cancelComposition()
        guard units.count >= 3, units.count <= 24 else { return }

        lock.lock()
        guard enabled else {
            lock.unlock()
            return
        }
        compositionToken &+= 1
        let expectedToken = compositionToken
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.compositionToken == expectedToken && self.enabled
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
            self.resetIdleTimerOnQueue()
            self.lock.lock()
            let matchesAfter = self.compositionToken == expectedToken && self.enabled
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
        compositionToken &+= 1
        pendingCompositionWorkItem?.cancel()
        pendingCompositionWorkItem = nil
        if let modelHandle {
            fy_context_model_cancel(modelHandle)
        }
        lock.unlock()
    }

    func scheduleNextWords(
        left: String,
        right: String?,
        isTraditional: Bool,
        usesASCIIPunctuation: Bool,
        completion: @escaping @Sendable ([String]) -> Void
    ) {
        cancelNextWords()
        let trimmed = left.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion([])
            return
        }

        lock.lock()
        guard enabled else {
            lock.unlock()
            completion([])
            return
        }
        predictionToken &+= 1
        let expectedToken = predictionToken
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = self.predictionToken == expectedToken && self.enabled
            self.lock.unlock()
            guard stillCurrent, let handle = self.ensureLoaded() else {
                completion([])
                return
            }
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
                self.resetIdleTimerOnQueue()
                completion([])
                return
            }
            self.resetIdleTimerOnQueue()
            let filtered = Self.filterPredictions(
                raw,
                usesASCIIPunctuation: usesASCIIPunctuation,
                limit: 5
            )
            self.lock.lock()
            let matchesAfter = self.predictionToken == expectedToken && self.enabled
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
        predictionToken &+= 1
        pendingPredictionWorkItem?.cancel()
        pendingPredictionWorkItem = nil
        if let modelHandle {
            fy_context_model_cancel(modelHandle)
        }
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
            let isMark = !item.text.isEmpty && !item.text.unicodeScalars.contains {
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
        case "、": "\\"
        case "“", "”": "\""
        case "‘", "’": "'"
        case "（": "("
        case "）": ")"
        case "《": "<"
        case "》": ">"
        case "……", "…": "..."
        case "——", "—": "--"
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
        guard !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let first = candidates.first
        else {
            return nil
        }
        let targetLength = first.count
        let pool = Array(candidates.filter { $0.count == targetLength }.prefix(10))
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

import Foundation
import Darwin
#if DEBUG && os(iOS)
import OSLog
private let keyboardPerformanceLogger = Logger(subsystem: "com.shendongchun.inputmethod.windwhisper.ios.keyboard", category: "Performance")
#endif

enum InputEngineError: Error, LocalizedError {
    case missingBundledData
    case runtime(code: Int32, message: String)
    case invalidUTF8Offset
    case smokeAssertion(String)

    var errorDescription: String? {
        switch self {
        case .missingBundledData:
            "The bundled dictionary is missing."
        case .runtime(let code, let message):
            "Input engine error \(code): \(message)"
        case .invalidUTF8Offset:
            "The input engine returned an invalid composition offset."
        case .smokeAssertion(let message):
            "Input-engine smoke test failed: \(message)"
        }
    }
}

struct InputServicePaths: Sendable {
    static let customSyncDirectoryKey = "WindWhisperSyncDirectoryPath"

    let sharedData: URL
    let userData: URL
    /// Static/custom dictionary data. This may live in an App Group and is
    /// intentionally separate from writable runtime data in `userData`.
    let customWords: URL?
    let logs: URL

#if os(macOS)
    static func defaultUserDataURL() -> URL {
        let identifier = InputEnginePlatform.persistentDataIdentifier
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
            .appendingPathComponent("User", isDirectory: true)
    }
#endif

    static func applicationDefaults(bundle: Bundle = .main) throws -> Self {
        guard let resources = bundle.resourceURL else {
            throw InputEngineError.missingBundledData
        }
        let sharedData = resources
        let dictionary = sharedData.appendingPathComponent("fy.dict.yaml")
        guard FileManager.default.fileExists(atPath: dictionary.path) else {
            throw InputEngineError.missingBundledData
        }

        let identifier = InputEnginePlatform.persistentDataIdentifier
        #if os(macOS)
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
        let applicationSupport = library.appendingPathComponent("Application Support", isDirectory: true)
        let logsRoot = library.appendingPathComponent("Logs", isDirectory: true)
        #else
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let logsRoot = applicationSupport.appendingPathComponent("Logs", isDirectory: true)
        #endif
        let root = applicationSupport.appendingPathComponent(identifier, isDirectory: true)
        #if os(macOS)
        let suiteDefaults = UserDefaults(suiteName: identifier)
        let rawCustomPath = (suiteDefaults?.string(forKey: Self.customSyncDirectoryKey)
            ?? UserDefaults.standard.string(forKey: Self.customSyncDirectoryKey)
            ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let userData = rawCustomPath.isEmpty
            ? root.appendingPathComponent("User", isDirectory: true)
            : URL(fileURLWithPath: (rawCustomPath as NSString).expandingTildeInPath, isDirectory: true)
        #else
        let userData = root.appendingPathComponent("User", isDirectory: true)
        #endif
        return Self(
            sharedData: sharedData,
            userData: userData,
            customWords: userData.appendingPathComponent("custom_words.tsv"),
            logs: logsRoot
                .appendingPathComponent(identifier, isDirectory: true)
        )
    }

    static func temporary(root: URL, sharedData: URL) -> Self {
        let userData = root.appendingPathComponent("User", isDirectory: true)
        return Self(
            sharedData: sharedData,
            userData: userData,
            customWords: userData.appendingPathComponent("custom_words.tsv"),
            logs: root.appendingPathComponent("Logs", isDirectory: true)
        )
    }
}

private struct NativeDictionaryEntry: Sendable {
    let text: String
    let code: String
    let weight: Int
    let order: Int
}

private struct NativeSentencePath {
    let text: String
    let unigramLogProb: Double
    let segmentCount: Int
}

private struct NativeSentenceMatchResult {
    let complete: [String]
    let partial: [String]
}

private struct NativeStatisticalLanguageModel {
    struct Builder {
        private var bigramFrequencies = [UInt64: Float]()
        private var trigramFrequencies = [UInt64: Float]()

        mutating func observe(text: String, frequency: Int) {
            let scalars = text.unicodeScalars.map(\.value)
            guard frequency > 0, (2...12).contains(scalars.count) else { return }
            let contribution = Float(log1p(Double(frequency)))
            for index in 1..<scalars.count {
                bigramFrequencies[Self.bigramKey(scalars[index - 1], scalars[index]), default: 0]
                    += contribution
            }
            guard scalars.count >= 3 else { return }
            for index in 2..<scalars.count {
                trigramFrequencies[
                    Self.trigramKey(scalars[index - 2], scalars[index - 1], scalars[index]),
                    default: 0
                ] += contribution
            }
        }

        func build() -> NativeStatisticalLanguageModel {
            NativeStatisticalLanguageModel(
                bigramFrequencies: bigramFrequencies,
                trigramFrequencies: trigramFrequencies
            )
        }

        private static func bigramKey(_ first: UInt32, _ second: UInt32) -> UInt64 {
            UInt64(first) << 21 | UInt64(second)
        }

        private static func trigramKey(_ first: UInt32, _ second: UInt32, _ third: UInt32) -> UInt64 {
            UInt64(first) << 42 | UInt64(second) << 21 | UInt64(third)
        }
    }

    private let bigramFrequencies: [UInt64: Float]
    private let trigramFrequencies: [UInt64: Float]

    func score(text: String) -> Double {
        let scalars = text.unicodeScalars.map(\.value)
        guard scalars.count >= 2 else { return 0 }

        var bigramScore = 0.0
        for index in 1..<scalars.count {
            let key = UInt64(scalars[index - 1]) << 21 | UInt64(scalars[index])
            bigramScore += log1p(Double(bigramFrequencies[key, default: 0]))
        }
        bigramScore /= Double(scalars.count - 1)

        guard scalars.count >= 3 else { return bigramScore }
        var trigramScore = 0.0
        for index in 2..<scalars.count {
            let key = UInt64(scalars[index - 2]) << 42
                | UInt64(scalars[index - 1]) << 21
                | UInt64(scalars[index])
            trigramScore += log1p(Double(trigramFrequencies[key, default: 0]))
        }
        trigramScore /= Double(scalars.count - 2)
        return bigramScore * 0.8 + trigramScore * 1.2
    }

    func score(path: NativeSentencePath) -> Double {
        path.unigramLogProb + score(text: path.text) * 1.5
    }
}

private final class NativeDictionary: @unchecked Sendable {
    // Range maxima let a query split around its next best entry without
    // copying or sorting all entries matching a short prefix.
    final class RankedIndex {
        let entries: [NativeDictionaryEntry]
        private let size: Int
        private var weighted: [Int]
        private var singles: [Int]

        init(_ entries: [NativeDictionaryEntry]) {
            self.entries = entries
            var size = 1
            while size < entries.count { size *= 2 }
            self.size = size
            weighted = Array(repeating: -1, count: size * 2)
            singles = weighted
            for i in entries.indices { weighted[size + i] = i; singles[size + i] = i }
            if size > 1 {
                for i in stride(from: size - 1, through: 1, by: -1) {
                    weighted[i] = better(weighted[i * 2], weighted[i * 2 + 1], singleFirst: false)
                    singles[i] = better(singles[i * 2], singles[i * 2 + 1], singleFirst: true)
                }
            }
        }

        private func better(_ a: Int, _ b: Int, singleFirst: Bool) -> Int {
            if a < 0 { return b }
            if b < 0 { return a }
            let lhs = entries[a], rhs = entries[b]
            if singleFirst, (lhs.text.count == 1) != (rhs.text.count == 1) {
                return lhs.text.count == 1 ? a : b
            }
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight ? a : b }
            if lhs.order != rhs.order { return lhs.order < rhs.order ? a : b }
            return min(a, b)
        }

        func best(in range: Range<Int>, singleFirst: Bool) -> Int? {
            var lower = range.lowerBound + size, upper = range.upperBound + size
            var result = -1
            while lower < upper {
                if lower % 2 == 1 {
                    result = better(result, singleFirst ? singles[lower] : weighted[lower], singleFirst: singleFirst)
                    lower += 1
                }
                if upper % 2 == 1 {
                    upper -= 1
                    result = better(result, singleFirst ? singles[upper] : weighted[upper], singleFirst: singleFirst)
                }
                lower /= 2; upper /= 2
            }
            return result < 0 ? nil : result
        }
    }

    final class CandidateCursor {
        private struct Node {
            let range: Range<Int>
            let winner: Int
        }
        private let index: RankedIndex
        private let singleFirst: Bool
        private let code: String
        private let custom: Set<String>
        private var heap = [Node]()
        private let leading: [String]
        private var leadingOffset = 0
        private let trailing: [String]
        private var trailingOffset = 0
        private var seen = Set<String>()

        init(index: RankedIndex, code: String, singleFirst: Bool, custom: Set<String>, leading: [String], trailing: [String] = [], prefixRange: Range<Int>, exactRange: Range<Int>) {
            self.index = index
            self.code = code
            self.singleFirst = singleFirst
            self.custom = custom
            self.leading = leading
            self.trailing = trailing
            pushRange(prefixRange)
            // Exact entries may have user-defined priority. Their range is
            // small and is inserted separately from the unbounded prefix.
            if custom.isEmpty { pushRange(exactRange) }
            else { for i in exactRange { push(Node(range: i..<(i + 1), winner: i)) } }
        }

        private func precedes(_ a: Node, _ b: Node) -> Bool {
            let lhs = index.entries[a.winner], rhs = index.entries[b.winner]
            let lc = lhs.code == code && custom.contains(lhs.text)
            let rc = rhs.code == code && custom.contains(rhs.text)
            if lc != rc { return lc }
            if singleFirst, (lhs.text.count == 1) != (rhs.text.count == 1) { return lhs.text.count == 1 }
            if (lhs.code == code) != (rhs.code == code) { return lhs.code == code }
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return a.winner < b.winner
        }

        private func pushRange(_ range: Range<Int>) {
            if let winner = index.best(in: range, singleFirst: singleFirst) { push(Node(range: range, winner: winner)) }
        }

        private func push(_ node: Node) {
            heap.append(node)
            var i = heap.count - 1
            while i > 0 {
                let parent = (i - 1) / 2
                guard precedes(heap[i], heap[parent]) else { break }
                heap.swapAt(i, parent); i = parent
            }
        }

        private func pop() -> Node? {
            guard !heap.isEmpty else { return nil }
            if heap.count == 1 { return heap.removeLast() }
            let result = heap[0]
            heap[0] = heap.removeLast()
            var i = 0
            while i * 2 + 1 < heap.count {
                var child = i * 2 + 1
                if child + 1 < heap.count, precedes(heap[child + 1], heap[child]) { child += 1 }
                guard precedes(heap[child], heap[i]) else { break }
                heap.swapAt(child, i); i = child
            }
            return result
        }

        func next(limit: Int) -> [String] {
            var result = [String]()
            while result.count < limit {
                let text: String
                if leadingOffset < leading.count {
                    text = leading[leadingOffset]; leadingOffset += 1
                } else if let node = pop() {
                    text = index.entries[node.winner].text
                    pushRange(node.range.lowerBound..<node.winner)
                    pushRange((node.winner + 1)..<node.range.upperBound)
                } else if trailingOffset < trailing.count {
                    text = trailing[trailingOffset]; trailingOffset += 1
                } else { break }
                if seen.insert(text).inserted { result.append(text) }
            }
            return result
        }

        var hasMore: Bool {
            leadingOffset < leading.count || !heap.isEmpty || trailingOffset < trailing.count
        }
    }
    private struct CandidateCacheKey: Hashable {
        let schemaIdentifier: String
        let code: String
        let limit: Int
    }

#if os(iOS)
    private let baseShapeEntries: [NativeDictionaryEntry]
    private var shapeEntries: [NativeDictionaryEntry]
    private var customShapeTextsByCode: [String: Set<String>]
    private var shapeCodesByText: [String: [String]]
    private var customShapeTexts: Set<String>
#else
    private let shapeEntries: [NativeDictionaryEntry]
    private let shapeCodesByText: [String: [String]]
    private let customShapeTexts: Set<String>
#endif
    private let pinyinEntries: [NativeDictionaryEntry]
    private let flypyPhoneticEntries: [NativeDictionaryEntry]
    private var shapeRankedIndex: RankedIndex!
    private var pinyinRankedIndex: RankedIndex!
    private var phoneticRankedIndex: RankedIndex!
    private let buildsRankedIndexes: Bool
    private let languageModel: NativeStatisticalLanguageModel
    private let logCorpusScale: Double
    private let candidateCacheLock = NSLock()
    private var candidateCache = [CandidateCacheKey: [String]]()
    private var candidateCacheOrder = [CandidateCacheKey]()
    private let candidateCacheCapacity = 128

    init(
        sharedData: URL,
        customWords: URL?,
        enabledSchemas: Set<FengYuSchema>,
        buildsRankedIndexes: Bool = false
    ) throws {
        self.buildsRankedIndexes = buildsRankedIndexes
        let dictionaryURL = sharedData.appendingPathComponent("fy.dict.yaml")
        guard FileManager.default.fileExists(atPath: dictionaryURL.path) else {
            throw InputEngineError.missingBundledData
        }

        let needsShape = enabledSchemas.contains(.flypy)
        let needsPinyin = enabledSchemas.contains(.fullPinyin)
        let needsFlypyPhonetic = enabledSchemas.contains(.flypyPhonetic)
        var includedSources = Set<ConsolidatedSource>()
        if needsShape { includedSources.insert(.flypy) }
        if needsPinyin || needsFlypyPhonetic {
            includedSources.formUnion([.pinyin, .essay])
        }

        let allEntries = try Self.readConsolidatedEntries(
            at: dictionaryURL,
            includedSources: includedSources
        )
        let shape = allEntries.filter { $0.source == .flypy }
        var languageModelBuilder = NativeStatisticalLanguageModel.Builder()
        let customURL = customWords
#if os(iOS)
        baseShapeEntries = needsShape ? shape.map(\.entry) : []
        var shapeEntries = baseShapeEntries
        var customEntries = [NativeDictionaryEntry]()
#else
        var shapeEntries = needsShape ? shape.map(\.entry) : []
        var customEntries = [NativeDictionaryEntry]()
#endif
        if needsShape, let customURL, FileManager.default.fileExists(atPath: customURL.path) {
            customEntries = try Self.readCodedEntries(at: customURL, baseWeight: 3_000_000)
            shapeEntries.insert(contentsOf: customEntries, at: 0)
        }
        customShapeTexts = Set(customEntries.map(\.text))
#if os(iOS)
        customShapeTextsByCode = Dictionary(grouping: customEntries, by: \.code)
            .mapValues { Set($0.map(\.text)) }
#endif
        self.shapeEntries = Self.sortedForPrefixSearch(shapeEntries)
        shapeCodesByText = needsShape ? Self.shapeCodesByText(shapeEntries) : [:]

        let pinyinRows = allEntries.filter { $0.source == .pinyin }.map(\.entry)
        let essayRows = allEntries.filter { $0.source == .essay }.map(\.entry)
        let characterRows = pinyinRows
        var primaryPinyin = [Character: (code: String, weight: Int)]()
        for entry in characterRows where entry.text.count == 1 {
            guard let character = entry.text.first else { continue }
            let normalizedCode = Self.normalizedPinyin(entry.code)
            if let existing = primaryPinyin[character] {
                if entry.weight > existing.weight ||
                    (entry.weight == existing.weight && existing.code.count == 1 && normalizedCode.count > 1) {
                    primaryPinyin[character] = (normalizedCode, entry.weight)
                }
            } else {
                primaryPinyin[character] = (normalizedCode, entry.weight)
            }
        }

        var pinyin = needsPinyin ? characterRows.map {
            NativeDictionaryEntry(text: $0.text, code: Self.normalizedPinyin($0.code), weight: $0.weight, order: $0.order)
        } : []
        var flypyPhonetic = needsFlypyPhonetic ? characterRows.compactMap { entry -> NativeDictionaryEntry? in
            guard let code = Self.flypySyllable(entry.code) else { return nil }
            return NativeDictionaryEntry(
                text: entry.text,
                code: code,
                weight: entry.weight,
                order: entry.order
            )
        } : []

        var order = pinyin.count
        var simplifiedCharacterCache = [Character: String]()
        func simplifiedText(_ text: String) -> String {
            text.reduce(into: "") { result, character in
                if let cached = simplifiedCharacterCache[character] {
                    result += cached
                    return
                }
                let source = String(character)
                let simplified = source.applyingTransform(
                    StringTransform(rawValue: "Hant-Hans"),
                    reverse: false
                ) ?? source
                simplifiedCharacterCache[character] = simplified
                result += simplified
            }
        }
        for entry in essayRows {
            let simplified = simplifiedText(entry.text)
            if entry.weight >= 100 {
                languageModelBuilder.observe(text: simplified, frequency: entry.weight)
            }
            let code: String
            let flypyCode: String
            let rawSyllables = entry.code.split(separator: "'").map { Self.normalizedPinyin(String($0)) }
            if entry.code.contains("'") && rawSyllables.count == simplified.count && rawSyllables.allSatisfy({ !$0.isEmpty }) {
                var encoded = ""
                var valid = true
                for syl in rawSyllables {
                    guard let sp = Self.flypySyllable(syl) else {
                        valid = false
                        break
                    }
                    encoded += sp
                }
                guard valid else { continue }
                code = rawSyllables.joined()
                flypyCode = encoded
            } else {
                var fallbackCode = ""
                var fallbackFlypy = ""
                var complete = true
                for character in simplified {
                    guard let syllable = primaryPinyin[character]?.code,
                        let encodedSyllable = Self.flypySyllable(syllable)
                    else {
                        complete = false
                        break
                    }
                    fallbackCode += syllable
                    fallbackFlypy += encodedSyllable
                }
                guard complete else { continue }
                code = fallbackCode
                flypyCode = fallbackFlypy
            }
            if needsPinyin {
                pinyin.append(NativeDictionaryEntry(
                    text: simplified,
                    code: code,
                    weight: entry.weight,
                    order: order
                ))
            }
            if needsFlypyPhonetic {
                flypyPhonetic.append(NativeDictionaryEntry(
                    text: simplified,
                    code: flypyCode,
                    weight: entry.weight,
                    order: order
                ))
            }
            order += 1
        }

        pinyinEntries = Self.sortedForPrefixSearch(pinyin)
        flypyPhoneticEntries = Self.sortedForPrefixSearch(flypyPhonetic)
        languageModel = languageModelBuilder.build()
        let maxWeight = max(
            pinyinEntries.lazy.map(\.weight).max() ?? 0,
            flypyPhoneticEntries.lazy.map(\.weight).max() ?? 0
        )
        logCorpusScale = max(14.0, log1p(Double(maxWeight)) + 2.5)
        if buildsRankedIndexes {
            shapeRankedIndex = RankedIndex(self.shapeEntries)
            pinyinRankedIndex = RankedIndex(pinyinEntries)
            phoneticRankedIndex = RankedIndex(flypyPhoneticEntries)
        }
    }

    private enum ConsolidatedSource: Hashable {
        case flypy
        case pinyin
        case essay
    }

    private struct ConsolidatedEntry {
        let entry: NativeDictionaryEntry
        let source: ConsolidatedSource
    }

    private static func readConsolidatedEntries(
        at url: URL,
        includedSources: Set<ConsolidatedSource>
    ) throws -> [ConsolidatedEntry] {
        let contents = try String(contentsOf: url, encoding: .utf8)
        var entries = [ConsolidatedEntry]()
        for line in contents.split(whereSeparator: \.isNewline) {
            if line.isEmpty || line.first == "#" || line.first == "-" { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 5,
                let weight = Int(fields[2]),
                let order = Int(fields[4])
            else { continue }
            let source: ConsolidatedSource?
            switch fields[3] {
            case "flypy": source = .flypy
            case "pinyin": source = .pinyin
            case "essay": source = .essay
            default: source = nil
            }
            guard let source, includedSources.contains(source) else { continue }
            let text = String(fields[0])
            let code = String(fields[1]).lowercased()
            guard !text.isEmpty, !code.isEmpty,
                code.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'" ) })
            else { continue }
            entries.append(ConsolidatedEntry(
                entry: NativeDictionaryEntry(text: text, code: code, weight: weight, order: order),
                source: source
            ))
        }
        return entries
    }

#if os(iOS)
    func reloadCustomWords(at url: URL) throws {
        let custom = FileManager.default.fileExists(atPath: url.path)
            ? try Self.readCodedEntries(at: url, baseWeight: 3_000_000) : []
        let entries = Self.sortedForPrefixSearch(custom + baseShapeEntries)
        let codes = Self.shapeCodesByText(entries)
        let customTexts = Dictionary(grouping: custom, by: \.code).mapValues { Set($0.map(\.text)) }
        let rankedIndex = buildsRankedIndexes ? RankedIndex(entries) : nil
        candidateCacheLock.lock()
        defer { candidateCacheLock.unlock() }
        shapeEntries = entries
        shapeRankedIndex = rankedIndex
        shapeCodesByText = codes
        customShapeTextsByCode = customTexts
        customShapeTexts = Set(custom.map(\.text))
        candidateCache.removeAll()
        candidateCacheOrder.removeAll()
    }

#endif
    /// User phrases are committed exactly as written, so they bypass the
    /// simplified/traditional conversion applied to dictionary candidates.
    func isCustomPhrase(_ text: String, schema: FengYuSchema) -> Bool {
        schema == .flypy && customShapeTexts.contains(text)
    }

    func candidates(for code: String, schema: FengYuSchema, limit: Int = 100, frequencies: [String: Double] = [:]) -> [String] {
#if os(iOS)
        candidateCacheLock.lock()
        defer { candidateCacheLock.unlock() }
#endif
        guard !code.isEmpty, limit > 0 else { return [] }
        let normalized = schema == .fullPinyin ? Self.normalizedPinyin(code) : code.lowercased()
        guard !normalized.isEmpty else { return [] }
        let cacheKey = CandidateCacheKey(
            schemaIdentifier: schema.rawValue,
            code: normalized,
            limit: limit
        )
#if !os(iOS)
        candidateCacheLock.lock()
#endif
        let cached = candidateCache[cacheKey]
#if !os(iOS)
        candidateCacheLock.unlock()
#endif
        if frequencies.isEmpty, let cached { return cached }

        let entries: [NativeDictionaryEntry]
        switch schema {
        case .flypy:
            entries = shapeEntries
        case .flypyPhonetic:
            entries = flypyPhoneticEntries
        case .fullPinyin:
            entries = pinyinEntries
        }
        let start = Self.lowerBound(in: entries, prefix: normalized)
        var matches = [NativeDictionaryEntry]()
        var index = start
        while index < entries.count, entries[index].code.hasPrefix(normalized) {
            if index - start < 20_000 || frequencies[entries[index].text, default: 0] >= UserFrequencyDecay.pruneThreshold {
                matches.append(entries[index])
            }
            index += 1
            if index - start >= 20_000 && frequencies.isEmpty { break }
        }
        matches.sort {
#if os(iOS)
            if schema == .flypy {
                let customTexts = customShapeTextsByCode[normalized] ?? []
                let lhsCustom = $0.code == normalized && customTexts.contains($0.text)
                let rhsCustom = $1.code == normalized && customTexts.contains($1.text)
                if lhsCustom != rhsCustom { return lhsCustom }
            }
#endif
            if schema == .flypy, normalized.count < 4 {
                let lhsSingleCharacter = $0.text.count == 1
                let rhsSingleCharacter = $1.text.count == 1
                if lhsSingleCharacter != rhsSingleCharacter { return lhsSingleCharacter }
            }
            let lhsExact = $0.code == normalized
            let rhsExact = $1.code == normalized
            if lhsExact != rhsExact { return lhsExact }
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            return $0.order < $1.order
        }

        let sentenceResult: NativeSentenceMatchResult
        switch schema {
        case .flypy:
            sentenceResult = NativeSentenceMatchResult(complete: [], partial: [])
        case .flypyPhonetic, .fullPinyin:
            sentenceResult = Self.sentenceCandidates(
                for: normalized,
                in: entries,
                schema: schema,
                languageModel: languageModel,
                logCorpusScale: logCorpusScale,
                limit: min(limit, 20)
            )
        }

        var seen = Set<String>()
        var result = [String]()
        let rankedMatches: [String]
        if schema == .flypy {
            rankedMatches = matches.map(\.text)
        } else {
            let exactMatches = matches.filter { $0.code == normalized }.map(\.text)
            let prefixMatches = matches.filter { $0.code != normalized }.map(\.text)
            let leading: [String]
            let trailing: [String]
            if !sentenceResult.complete.isEmpty {
                leading = Self.uniqueTexts(sentenceResult.complete + exactMatches)
                trailing = []
            } else {
                leading = Self.uniqueTexts(exactMatches)
                trailing = exactMatches.isEmpty ? sentenceResult.partial : []
            }
            rankedMatches = leading + prefixMatches + trailing
        }
        let personalized = frequencies.isEmpty ? rankedMatches : rankedMatches.enumerated().sorted {
            let lhs = frequencies[$0.element, default: 0], rhs = frequencies[$1.element, default: 0]
            return abs(lhs - rhs) > 1e-9 ? lhs > rhs : $0.offset < $1.offset
        }.map(\.element)
        for text in personalized where seen.insert(text).inserted {
            result.append(text)
            if result.count == limit { break }
        }
#if !os(iOS)
        candidateCacheLock.lock()
#endif
        if frequencies.isEmpty, candidateCache[cacheKey] == nil {
            if candidateCacheOrder.count >= candidateCacheCapacity {
                let evictedKey = candidateCacheOrder.removeFirst()
                candidateCache.removeValue(forKey: evictedKey)
            }
            candidateCache[cacheKey] = result
            candidateCacheOrder.append(cacheKey)
        }
#if !os(iOS)
        candidateCacheLock.unlock()
#endif
        return result
    }

    func makeCandidateCursor(for code: String, schema: FengYuSchema, frequencies: [String: Double] = [:]) -> CandidateCursor {
        candidateCacheLock.lock()
        let index: RankedIndex = schema == .flypy ? shapeRankedIndex
            : schema == .fullPinyin ? pinyinRankedIndex : phoneticRankedIndex
        #if os(iOS)
        let custom = schema == .flypy ? customShapeTextsByCode[code] ?? [] : []
        #else
        let custom = Set<String>()
        #endif
        candidateCacheLock.unlock()
        let normalized = schema == .fullPinyin ? Self.normalizedPinyin(code) : code.lowercased()
        guard !normalized.isEmpty else {
            return CandidateCursor(
                index: index,
                code: "",
                singleFirst: false,
                custom: [],
                leading: [],
                trailing: [],
                prefixRange: 0..<0,
                exactRange: 0..<0
            )
        }
        let entries = index.entries
        let start = Self.lowerBound(in: entries, prefix: normalized)
        let exactEnd = Self.lowerBound(in: entries, prefix: normalized + "!")
        let end = Self.lowerBound(in: entries, prefix: normalized + "{")
        let leading: [String]
        let trailing: [String]
        if schema == .flypy {
            leading = []
            trailing = []
        } else {
            let exactTexts = entries[start..<exactEnd].sorted {
                if $0.weight != $1.weight { return $0.weight > $1.weight }
                return $0.order < $1.order
            }.map(\.text)
            let sentenceResult = Self.sentenceCandidates(
                for: normalized,
                in: entries,
                schema: schema,
                languageModel: languageModel,
                logCorpusScale: logCorpusScale,
                limit: 20
            )
            if !sentenceResult.complete.isEmpty {
                leading = Self.uniqueTexts(sentenceResult.complete + exactTexts)
                trailing = []
            } else {
                leading = Self.uniqueTexts(exactTexts)
                trailing = exactTexts.isEmpty ? sentenceResult.partial : []
            }
        }
        var personalizedLeading = [String]()
        if !frequencies.isEmpty {
            let learnedEntries = entries[start..<end].enumerated().filter {
                frequencies[$0.element.text, default: 0] >= UserFrequencyDecay.pruneThreshold
            }.sorted {
                let lhs = $0.element, rhs = $1.element
                let lc = lhs.code == normalized && custom.contains(lhs.text)
                let rc = rhs.code == normalized && custom.contains(rhs.text)
                if lc != rc { return lc }
                if schema == .flypy, normalized.count < 4,
                   (lhs.text.count == 1) != (rhs.text.count == 1) { return lhs.text.count == 1 }
                if (lhs.code == normalized) != (rhs.code == normalized) { return lhs.code == normalized }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return $0.offset < $1.offset
            }.map { $0.element.text }
            var seen = Set<String>()
            let base = (leading + learnedEntries + trailing).filter {
                frequencies[$0, default: 0] >= UserFrequencyDecay.pruneThreshold && seen.insert($0).inserted
            }
            personalizedLeading = base.enumerated().sorted {
                let lhs = frequencies[$0.element, default: 0], rhs = frequencies[$1.element, default: 0]
                return abs(lhs - rhs) > 1e-9 ? lhs > rhs : $0.offset < $1.offset
            }.map(\.element)
        }
        return CandidateCursor(index: index, code: normalized,
            singleFirst: schema == .flypy && normalized.count < 4,
            custom: custom, leading: personalizedLeading + leading, trailing: trailing,
            prefixRange: exactEnd..<end,
            exactRange: schema == .flypy ? start..<exactEnd : start..<start)
    }

    func shapeCodeComment(for text: String, matchingPrefix prefix: String) -> String? {
#if os(iOS)
        candidateCacheLock.lock()
        defer { candidateCacheLock.unlock() }
#endif
        guard !prefix.isEmpty, let codes = shapeCodesByText[text] else { return nil }
        let matches = codes.filter { $0.hasPrefix(prefix) }
        guard !matches.isEmpty else { return nil }
        let longerMatches = matches.filter { $0.count > prefix.count }
        return (longerMatches.isEmpty ? matches : longerMatches)
            .prefix(3)
            .joined(separator: " / ")
    }

    private static func sentenceCandidates(
        for code: String,
        in entries: [NativeDictionaryEntry],
        schema: FengYuSchema,
        languageModel: NativeStatisticalLanguageModel,
        logCorpusScale: Double,
        limit: Int
    ) -> NativeSentenceMatchResult {
        let bytes = Array(code.utf8)
        guard !bytes.isEmpty else {
            return NativeSentenceMatchResult(complete: [], partial: [])
        }

        let pathLimit = max(limit, 16)
        let maximumTokenLength = 24
        var paths = Array(repeating: [NativeSentencePath](), count: bytes.count + 1)
        paths[0] = [NativeSentencePath(text: "", unigramLogProb: 0, segmentCount: 0)]

        for position in bytes.indices where !paths[position].isEmpty {
            let upperBound = min(bytes.count, position + maximumTokenLength)
            guard position < upperBound else { continue }
            for end in (position + 1)...upperBound {
                if schema == .flypyPhonetic, !(end - position).isMultiple(of: 2) {
                    continue
                }
                let token = String(decoding: bytes[position..<end], as: UTF8.self)
                let tokenEntries = exactEntries(for: token, in: entries, limit: 8)
                guard !tokenEntries.isEmpty else { continue }

                for path in paths[position] {
                    for entry in tokenEntries {
                        let tokenLogProb = log1p(Double(max(entry.weight, 0))) - logCorpusScale
                        paths[end].append(NativeSentencePath(
                            text: path.text + entry.text,
                            unigramLogProb: path.unigramLogProb + tokenLogProb,
                            segmentCount: path.segmentCount + 1
                        ))
                    }
                }
                paths[end] = rankedUniquePaths(
                    paths[end],
                    languageModel: languageModel,
                    limit: pathLimit
                )
            }
        }

        if !paths[bytes.count].isEmpty {
            let complete = rankedUniquePaths(
                paths[bytes.count],
                languageModel: languageModel,
                limit: limit
            ).map(\.text)
            return NativeSentenceMatchResult(complete: complete, partial: [])
        }

        if bytes.count > 1 {
            for bestEnd in stride(from: bytes.count - 1, through: 1, by: -1) where !paths[bestEnd].isEmpty {
                let tail = String(decoding: bytes[bestEnd..<bytes.count], as: UTF8.self)
                let partial = rankedUniquePaths(
                    paths[bestEnd],
                    languageModel: languageModel,
                    limit: min(limit, 8)
                ).map { $0.text + tail }
                return NativeSentenceMatchResult(complete: [], partial: partial)
            }
        }

        return NativeSentenceMatchResult(complete: [], partial: [])
    }

    private static func exactEntries(
        for code: String,
        in entries: [NativeDictionaryEntry],
        limit: Int
    ) -> [NativeDictionaryEntry] {
        let start = lowerBound(in: entries, prefix: code)
        guard start < entries.count, entries[start].code == code else { return [] }
        var result = [NativeDictionaryEntry]()
        var index = start
        while index < entries.count, entries[index].code == code, result.count < limit {
            result.append(entries[index])
            index += 1
        }
        return result
    }

    private static func rankedUniquePaths(
        _ paths: [NativeSentencePath],
        languageModel: NativeStatisticalLanguageModel,
        limit: Int
    ) -> [NativeSentencePath] {
        var seen = Set<String>()
        return paths.map { path in (path, languageModel.score(path: path)) }
            .sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                return $0.0.text < $1.0.text
            }
            .map(\.0)
            .filter { seen.insert($0.text).inserted }
            .prefix(limit)
            .map { $0 }
    }

    private static func uniqueTexts(_ texts: [String]) -> [String] {
        var seen = Set<String>()
        return texts.filter { seen.insert($0).inserted }
    }

    private static func isCustomWordsConflictFilename(_ name: String) -> Bool {
        guard name != "custom_words.tsv", name.hasSuffix(".tsv") else { return false }
        return name.hasPrefix("custom_words ") ||
               name.hasPrefix("custom_words-") ||
               name.hasPrefix("custom_words.sync-conflict-")
    }

    private static func reconcileCustomWordsConflictsIfNeeded(at url: URL) {
        guard url.lastPathComponent == "custom_words.tsv" else { return }
        let dir = url.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let conflicts = items.filter { isCustomWordsConflictFilename($0.lastPathComponent) }
        guard !conflicts.isEmpty else { return }

        struct SyncRecord {
            var text: String
            var code: String
            var weight: Int?
            var updatedAt: Int64
            var deleted: Bool
        }

        let nowTs = Int64(Date().timeIntervalSince1970)
        let retentionCutoff = nowTs - 90 * 86_400
        var merged = [String: SyncRecord]()
        var comments = [String]()
        var seenComments = Set<String>()

        func parseFile(_ fileURL: URL, collectComments: Bool) {
            guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            let mtime = Int64((attrs?[.modificationDate] as? Date ?? Date()).timeIntervalSince1970)
            var contents = raw
            if contents.hasPrefix("\u{FEFF}") { contents.removeFirst() }
            for rawLine in contents.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("#") || trimmed.hasPrefix("-") {
                    if collectComments,
                       trimmed != "# 词条<Tab>编码<Tab>可选权重",
                       trimmed != "# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除",
                       seenComments.insert(line).inserted {
                        comments.append(line)
                    }
                    continue
                }
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 2 || fields.count == 3 || fields.count == 5 else { continue }
                let text = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
                let code = fields[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !text.isEmpty, !code.isEmpty,
                      code.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") }) else { continue }
                let weight: Int? = fields.count >= 3 && !fields[2].trimmingCharacters(in: .whitespaces).isEmpty
                    ? Int(fields[2].trimmingCharacters(in: .whitespaces)) : nil
                if fields.count >= 3, !fields[2].trimmingCharacters(in: .whitespaces).isEmpty, weight == nil { continue }
                let updatedAt: Int64 = fields.count == 5
                    ? (Int64(fields[3].trimmingCharacters(in: .whitespaces)) ?? mtime) : mtime
                let deleted: Bool = fields.count == 5
                    ? (fields[4].trimmingCharacters(in: .whitespaces) == "1") : false
                let key = "\(text)\u{0}\(code)"
                let candidate = SyncRecord(text: text, code: code, weight: weight, updatedAt: updatedAt, deleted: deleted)
                if let existing = merged[key] {
                    if candidate.updatedAt > existing.updatedAt ||
                        (candidate.updatedAt == existing.updatedAt && candidate.deleted && !existing.deleted) {
                        merged[key] = candidate
                    }
                } else {
                    merged[key] = candidate
                }
            }
        }

        if FileManager.default.fileExists(atPath: url.path) {
            parseFile(url, collectComments: true)
        }
        for conflict in conflicts.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            parseFile(conflict, collectComments: false)
        }

        let retained = merged.values
            .filter { !$0.deleted || $0.updatedAt >= retentionCutoff }
            .sorted { ($0.code, $0.text) < ($1.code, $1.text) }
        var lines = ["# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除"]
        lines.append(contentsOf: comments)
        for rec in retained {
            let w = rec.weight.map(String.init) ?? ""
            lines.append("\(rec.text)\t\(rec.code)\t\(w)\t\(rec.updatedAt)\t\(rec.deleted ? 1 : 0)")
        }
        let output = lines.joined(separator: "\n") + "\n"
        if (try? output.write(to: url, atomically: true, encoding: .utf8)) != nil {
            for conflict in conflicts {
                try? FileManager.default.removeItem(at: conflict)
            }
        }
    }

    private static func readCodedEntries(at url: URL, baseWeight: Int) throws -> [NativeDictionaryEntry] {
        reconcileCustomWordsConflictsIfNeeded(at: url)
        var contents = try String(contentsOf: url, encoding: .utf8)
        if contents.hasPrefix("\u{FEFF}") { contents.removeFirst() }
        var entries = [NativeDictionaryEntry]()
        for line in contents.split(whereSeparator: \.isNewline) {
            if line.isEmpty || line.first == "#" || line.first == "-" { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2 || fields.count == 3 || fields.count == 5 else { continue }
            if fields.count == 5 && fields[4].trimmingCharacters(in: .whitespaces) == "1" {
                continue
            }
            let text = String(fields[0])
            let code = String(fields[1]).lowercased()
            guard !text.isEmpty, !code.isEmpty,
                code.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "'") })
            else { continue }
            let weightField = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespaces) : ""
            let explicitWeight = weightField.isEmpty ? nil : Int(weightField)
            entries.append(NativeDictionaryEntry(
                text: text,
                code: code,
                weight: explicitWeight ?? max(0, baseWeight - entries.count),
                order: entries.count
            ))
        }
        return entries
    }

    private static func sortedForPrefixSearch(_ entries: [NativeDictionaryEntry]) -> [NativeDictionaryEntry] {
        entries.sorted {
            if $0.code != $1.code { return $0.code < $1.code }
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            return $0.order < $1.order
        }
    }

    private static func shapeCodesByText(
        _ entries: [NativeDictionaryEntry]
    ) -> [String: [String]] {
        var result = [String: [String]]()
        var seen = [String: Set<String>]()
        for entry in entries where entry.code.count <= 4 {
            if seen[entry.text, default: []].insert(entry.code).inserted {
                result[entry.text, default: []].append(entry.code)
            }
        }
        for text in Array(result.keys) {
            result[text]?.sort {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0 < $1
            }
        }
        return result
    }

    private static func lowerBound(in entries: [NativeDictionaryEntry], prefix: String) -> Int {
        var lower = 0
        var upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].code < prefix {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private static func normalizedPinyin(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter }
    }

    private static func flypySyllable(_ rawValue: String) -> String? {
        let value = rawValue.lowercased().replacingOccurrences(of: "ü", with: "v")
        let zeroInitial: [String: String] = [
            "a": "aa", "ai": "ai", "an": "an", "ang": "ah", "ao": "ao",
            "e": "ee", "ei": "ei", "en": "en", "eng": "eg", "er": "er",
            "o": "oo", "ou": "ou",
        ]
        if let code = zeroInitial[value] { return code }

        let initial: String
        let final: String
        if value.hasPrefix("zh") || value.hasPrefix("ch") || value.hasPrefix("sh") {
            initial = String(value.prefix(2))
            final = String(value.dropFirst(2))
        } else {
            guard let first = value.first else { return nil }
            initial = String(first)
            final = String(value.dropFirst())
        }
        let initialKey: [String: String] = ["zh": "v", "ch": "i", "sh": "u"]
        let finalKey: [String: String] = [
            "a": "a", "o": "o", "e": "e", "i": "i", "u": "u", "v": "v",
            "iu": "q", "ei": "w", "uan": "r", "ue": "t", "ve": "t",
            "un": "y", "uo": "o", "ie": "p", "iong": "s", "ong": "s",
            "ing": "k", "uai": "k", "ai": "d", "en": "f", "eng": "g",
            "iang": "l", "uang": "l", "ang": "h", "ian": "m", "an": "j",
            "ou": "z", "ua": "x", "ia": "x", "iao": "n", "ao": "c",
            "ui": "v", "in": "b",
        ]
        guard let second = finalKey[final] else { return nil }
        return (initialKey[initial] ?? initial) + second
    }

    static let validPinyinSyllables: Set<String> = [
        "a", "ai", "an", "ang", "ao", "ba", "bai", "ban", "bang", "bao", "bei", "ben", "beng",
        "bi", "bian", "biang", "biao", "bie", "bin", "bing", "bo", "bu", "ca", "cai", "can",
        "cang", "cao", "ce", "cei", "cen", "ceng", "cha", "chai", "chan", "chang", "chao", "che",
        "chen", "cheng", "chi", "chong", "chou", "chu", "chua", "chuai", "chuan", "chuang",
        "chui", "chun", "chuo", "ci", "cong", "cou", "cu", "cuan", "cui", "cun", "cuo", "da",
        "dai", "dan", "dang", "dao", "de", "dei", "den", "deng", "di", "dia", "dian", "diao",
        "die", "ding", "diu", "dong", "dou", "du", "duan", "dui", "dun", "duo", "e", "ei", "en",
        "eng", "er", "fa", "fan", "fang", "fei", "fen", "feng", "fiao", "fo", "fou", "fu", "ga",
        "gai", "gan", "gang", "gao", "ge", "gei", "gen", "geng", "gong", "gou", "gu", "gua",
        "guai", "guan", "guang", "gui", "gun", "guo", "ha", "hai", "han", "hang", "hao", "he",
        "hei", "hen", "heng", "hong", "hou", "hu", "hua", "huai", "huan", "huang", "hui",
        "hun", "huo", "ji", "jia", "jian", "jiang", "jiao", "jie", "jin", "jing", "jiong", "jiu",
        "ju", "juan", "jue", "jun", "ka", "kai", "kan", "kang", "kao", "ke", "kei", "ken",
        "keng", "kong", "kou", "ku", "kua", "kuai", "kuan", "kuang", "kui", "kun", "kuo", "la",
        "lai", "lan", "lang", "lao", "le", "lei", "leng", "li", "lia", "lian", "liang", "liao",
        "lie", "lin", "ling", "liu", "lo", "long", "lou", "lu", "luan", "lun", "luo", "lv",
        "lve", "ma", "mai", "man", "mang", "mao", "me", "mei", "men", "meng", "mi", "mian",
        "miao", "mie", "min", "ming", "miu", "mo", "mou", "mu", "na", "nai", "nan", "nang",
        "nao", "ne", "nei", "nen", "neng", "ni", "nian", "niang", "niao", "nie", "nin", "ning",
        "niu", "nong", "nou", "nu", "nuan", "nun", "nuo", "nv", "nve", "o", "ou", "pa", "pai",
        "pan", "pang", "pao", "pei", "pen", "peng", "pi", "pian", "piao", "pie", "pin", "ping",
        "po", "pou", "pu", "qi", "qia", "qian", "qiang", "qiao", "qie", "qin", "qing", "qiong",
        "qiu", "qu", "quan", "que", "qun", "ran", "rang", "rao", "re", "ren", "reng", "ri",
        "rong", "rou", "ru", "rua", "ruan", "rui", "run", "ruo", "sa", "sai", "san", "sang",
        "sao", "se", "sen", "seng", "sha", "shai", "shan", "shang", "shao", "she", "shei",
        "shen", "sheng", "shi", "shou", "shu", "shua", "shuai", "shuan", "shuang", "shui",
        "shun", "shuo", "si", "song", "sou", "su", "suan", "sui", "sun", "suo", "ta", "tai",
        "tan", "tang", "tao", "te", "tei", "teng", "ti", "tian", "tiao", "tie", "ting", "tong",
        "tou", "tu", "tuan", "tui", "tun", "tuo", "wa", "wai", "wan", "wang", "wei", "wen",
        "weng", "wo", "wu", "xi", "xia", "xian", "xiang", "xiao", "xie", "xin", "xing",
        "xiong", "xiu", "xu", "xuan", "xue", "xun", "ya", "yan", "yang", "yao", "ye", "yi",
        "yin", "ying", "yo", "yong", "you", "yu", "yuan", "yue", "yun", "za", "zai", "zan",
        "zang", "zao", "ze", "zei", "zen", "zeng", "zha", "zhai", "zhan", "zhang", "zhao",
        "zhe", "zhei", "zhen", "zheng", "zhi", "zhong", "zhou", "zhu", "zhua", "zhuai",
        "zhuan", "zhuang", "zhui", "zhun", "zhuo", "zi", "zong", "zou", "zu", "zuan", "zui",
        "zun", "zuo",
    ]

    static let flypyPairToSyllable: [String: String] = {
        var map = [String: String]()
        // Prefer longer canonical syllables deterministically (e.g. "luo" over "lo" for "lo").
        let ordered = validPinyinSyllables.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0 < $1
        }
        for syllable in ordered {
            if let code = flypySyllable(syllable), map[code] == nil {
                map[code] = syllable
            }
        }
        return map
    }()

    static func segmentPinyinUnits(
        buffer rawBuffer: String,
        schema: FengYuSchema
    ) -> [(kind: String, syllable: String)] {
        let lower = rawBuffer.lowercased()
        switch schema {
        case .flypy:
            return []
        case .flypyPhonetic:
            let letters = lower.filter { $0.isASCII && $0.isLetter }
            guard !letters.isEmpty else { return [] }
            let chars = Array(letters)
            var units = [(kind: String, syllable: String)]()
            var index = 0
            while index + 1 < chars.count {
                let pair = String(chars[index...index + 1])
                guard let syllable = flypyPairToSyllable[pair] else {
                    return []
                }
                units.append(("f", syllable))
                index += 2
            }
            if index < chars.count {
                let ch = chars[index]
                let initial: String
                switch ch {
                case "v": initial = "zh"
                case "i": initial = "ch"
                case "u": initial = "sh"
                default: initial = String(ch)
                }
                units.append(("p", initial))
            }
            return units
        case .fullPinyin:
            var units = [(kind: String, syllable: String)]()
            for segment in lower.split(separator: "'") {
                let s = String(segment)
                guard s.allSatisfy({ $0.isASCII && $0.isLetter }) else { return [] }
                let bytes = Array(s.utf8)
                let n = bytes.count
                // DP: maximize matched full syllables from left to right.
                var dp = Array(repeating: [String]?.none, count: n + 1)
                dp[0] = []
                for pos in 0..<n {
                    guard let prefix = dp[pos] else { continue }
                    let upper = min(n, pos + 6)
                    for end in (pos + 1)...upper {
                        let sub = String(decoding: bytes[pos..<end], as: UTF8.self)
                        guard validPinyinSyllables.contains(sub) else { continue }
                        let candidate = prefix + [sub]
                        if dp[end] == nil || candidate.count < dp[end]!.count {
                            dp[end] = candidate
                        }
                    }
                }
                if let matched = dp[n] {
                    for syl in matched {
                        units.append(("f", syl))
                    }
                } else if let bestEnd = (0..<n).reversed().first(where: { dp[$0] != nil }),
                          let matched = dp[bestEnd] {
                    for syl in matched {
                        units.append(("f", syl))
                    }
                    let tail = String(decoding: bytes[bestEnd..<n], as: UTF8.self)
                    units.append(("p", tail))
                } else {
                    units.append(("p", s))
                }
            }
            return units
        }
    }
}

struct InputEngineDiagnostics: Equatable, Sendable {
    let activeSessionCount: Int
    let snapshotAllocationCount: Int
    let residentMemoryBytes: UInt64
}

enum UserFrequencyDecay {
    static let halfLifeSeconds: Double = 30.0 * 86_400.0
    static let pruneThreshold: Double = 0.05
    static let maxScore: Double = 1_000_000_000.0
    private static let dayFactor: Double = 0.97715996843424565
    private static let hourFactor: Double = 0.99903775883378300
    private static let ln2PerSecond: Double = 2.674615808005474e-7

    static let dayDecay: [Double] = {
        var table = [Double]()
        table.reserveCapacity(366)
        var value = 1.0
        for _ in 0..<366 {
            table.append(value)
            value *= dayFactor
        }
        return table
    }()

    static let hourDecay: [Double] = {
        var table = [Double]()
        table.reserveCapacity(24)
        var value = 1.0
        for _ in 0..<24 {
            table.append(value)
            value *= hourFactor
        }
        return table
    }()

    static func decayScore(_ score: Double, lastUsedTs: Int64, nowTs: Int64) -> Double {
        guard score > 0, score.isFinite else { return 0 }
        let dt = nowTs - lastUsedTs
        if dt <= 0 { return score }
        let totalHours = dt / 3600
        let days = totalHours / 24
        let hours = totalHours % 24
        let remSecs = dt % 3600
        if days <= 365 {
            let subHour = remSecs > 0 ? (1.0 - Double(remSecs) * ln2PerSecond) : 1.0
            return score * dayDecay[Int(days)] * hourDecay[Int(hours)] * subHour
        }
        return score * exp2(-Double(dt) / halfLifeSeconds)
    }

    static func sanitizeDeviceId(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            (scalar.value >= 97 && scalar.value <= 122) ||
            (scalar.value >= 65 && scalar.value <= 90) ||
            (scalar.value >= 48 && scalar.value <= 57) ||
            scalar == "-" || scalar == "_"
        }
        let out = String(String.UnicodeScalarView(filtered).prefix(64))
        return out.isEmpty ? "local" : out
    }

    static func formatScore(_ score: Double) -> String {
        var out = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), score)
        if out.contains(".") {
            while out.last == "0" { out.removeLast() }
            if out.last == "." { out.removeLast() }
        }
        return out.isEmpty ? "0" : out
    }
}

// A separate lock file survives atomic replacement of the local device shard.
// Re-read the local shard under that lock before incrementing so separate
// processes on the same device never overwrite each other, while distinct
// devices write independent shards and merge linearly at read time.
private final class NativeUserFrequency {
    private struct Entry {
        var score: Double
        var lastUsedTs: Int64
    }

    private struct ShardCache {
        var entries: [String: Entry]
        var stamp: Date?
        var byteCount: UInt64?
    }

    let localShardURL: URL
    private let userData: URL
    private let lockURL: URL
    private let nowProvider: @Sendable () -> Int64
    private let lock = NSLock()
    private var shards = [String: ShardCache]()
    private var globalView = [String: Entry]()

    static func defaultDeviceId() -> String {
        let key = "WindWhisperDeviceId"
#if os(iOS)
        let defaults = UserDefaults(suiteName: "group.com.shendongchun.windwhisper") ?? .standard
        let prefix = "ios-"
#else
        let defaults = UserDefaults.standard
        let prefix = "macos-"
#endif
        if let existing = defaults.string(forKey: key), !existing.isEmpty {
            return UserFrequencyDecay.sanitizeDeviceId(existing)
        }
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let generated = prefix + hex
        defaults.set(generated, forKey: key)
        return generated
    }

    init(
        userData: URL,
        deviceId: String? = nil,
        nowProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    ) {
        self.userData = userData
        let sanitizedId = UserFrequencyDecay.sanitizeDeviceId(deviceId ?? Self.defaultDeviceId())
        self.localShardURL = userData.appendingPathComponent("user_frequency.\(sanitizedId).tsv")
        self.lockURL = userData.appendingPathComponent("user_frequency.\(sanitizedId).lock")
        self.nowProvider = nowProvider
        reload(forceAll: true)
    }

    private static func isShardFilename(_ name: String) -> Bool {
        if name == "user_frequency.tsv" { return true }
        return name.hasPrefix("user_frequency.") && name.hasSuffix(".tsv") &&
               name.count > "user_frequency..tsv".count
    }

    private static func parseShard(at url: URL) -> (entries: [String: Entry], stamp: Date?, size: UInt64?)? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let date = attributes?[.modificationDate] as? Date
        let size = attributes?[.size] as? UInt64
        let fallbackTs = max(Int64(0), Int64((date ?? Date()).timeIntervalSince1970))
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var loaded = [String: Entry]()
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            if line.isEmpty { continue }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard (fields.count == 4 || fields.count == 5),
                  FengYuSchema(rawValue: String(fields[0])) != nil,
                  !fields[1].isEmpty, !fields[2].isEmpty else { continue }
            let key = fields.prefix(3).joined(separator: "\t")
            if fields.count == 4 {
                guard let count = Int(fields[3]), (1...1_000_000_000).contains(count) else { continue }
                loaded[key] = Entry(score: Double(count), lastUsedTs: fallbackTs)
            } else {
                guard let score = Double(fields[3]),
                      score.isFinite, score > 0, score <= UserFrequencyDecay.maxScore,
                      let ts = Int64(fields[4]), ts >= 0 else { continue }
                loaded[key] = Entry(score: score, lastUsedTs: ts)
            }
        }
        return (loaded, date, size)
    }

    func reload(forceAll: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked(forceAll: forceAll)
    }

    private func reloadLocked(forceAll: Bool = false, skipLocal: Bool = false) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: userData,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var presentKeys = Set<String>()
        var files = [URL]()
        for item in items {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let name = item.lastPathComponent
            guard Self.isShardFilename(name) else { continue }
            presentKeys.insert(item.path)
            files.append(item)
        }

        var changed = false
        for cachedKey in Array(shards.keys) where !presentKeys.contains(cachedKey) {
            shards.removeValue(forKey: cachedKey)
            changed = true
        }

        for url in files {
            let key = url.path
            if skipLocal && key == localShardURL.path { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: key)
            let date = attrs?[.modificationDate] as? Date
            let size = attrs?[.size] as? UInt64
            if !forceAll, let cached = shards[key], cached.stamp == date, cached.byteCount == size {
                continue
            }
            if let parsed = Self.parseShard(at: url) {
                shards[key] = ShardCache(entries: parsed.entries, stamp: parsed.stamp, byteCount: parsed.size)
                changed = true
            }
        }

        if changed {
            rebuildGlobalViewLocked(nowTs: nowProvider())
        }
    }

    private func rebuildGlobalViewLocked(nowTs: Int64) {
        globalView.removeAll(keepingCapacity: true)
        for shard in shards.values {
            for (key, entry) in shard.entries {
                let decayed = UserFrequencyDecay.decayScore(entry.score, lastUsedTs: entry.lastUsedTs, nowTs: nowTs)
                guard decayed >= UserFrequencyDecay.pruneThreshold else { continue }
                let current = globalView[key].map {
                    UserFrequencyDecay.decayScore($0.score, lastUsedTs: $0.lastUsedTs, nowTs: nowTs)
                } ?? 0
                globalView[key] = Entry(
                    score: min(UserFrequencyDecay.maxScore, current + decayed),
                    lastUsedTs: nowTs
                )
            }
        }
    }

    func frequencies(schema: FengYuSchema, code: String) -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        let nowTs = nowProvider()
        let prefix = schema.rawValue + "\t" + code + "\t"
        var result = [String: Double]()
        for (key, entry) in globalView where key.hasPrefix(prefix) {
            let decayed = UserFrequencyDecay.decayScore(entry.score, lastUsedTs: entry.lastUsedTs, nowTs: nowTs)
            if decayed >= UserFrequencyDecay.pruneThreshold {
                result[String(key.dropFirst(prefix.count))] = decayed
            }
        }
        return result
    }

    func record(schema: FengYuSchema, code: String, text: String) {
        guard !code.isEmpty, !text.isEmpty,
              !code.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }),
              !text.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) else { return }
        lock.lock()
        defer { lock.unlock() }
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { return }
        defer { flock(descriptor, LOCK_UN) }

        let nowTs = nowProvider()
        var localEntries = Self.parseShard(at: localShardURL)?.entries ?? [:]
        let key = schema.rawValue + "\t" + code + "\t" + text
        let prior = localEntries[key].map {
            UserFrequencyDecay.decayScore($0.score, lastUsedTs: $0.lastUsedTs, nowTs: nowTs)
        } ?? 0
        localEntries[key] = Entry(
            score: min(UserFrequencyDecay.maxScore, prior + 1.0),
            lastUsedTs: nowTs
        )

        var pruned = [String: Entry]()
        pruned.reserveCapacity(localEntries.count)
        for (entryKey, entry) in localEntries {
            let decayed = UserFrequencyDecay.decayScore(entry.score, lastUsedTs: entry.lastUsedTs, nowTs: nowTs)
            if decayed >= UserFrequencyDecay.pruneThreshold {
                pruned[entryKey] = Entry(score: min(UserFrequencyDecay.maxScore, decayed), lastUsedTs: nowTs)
            }
        }

        let contents = pruned.keys.sorted().map { entryKey in
            let entry = pruned[entryKey]!
            return "\(entryKey)\t\(UserFrequencyDecay.formatScore(entry.score))\t\(entry.lastUsedTs)\n"
        }.joined()
        do {
            try contents.write(to: localShardURL, atomically: true, encoding: .utf8)
            let attrs = try FileManager.default.attributesOfItem(atPath: localShardURL.path)
            shards[localShardURL.path] = ShardCache(
                entries: pruned,
                stamp: attrs[.modificationDate] as? Date,
                byteCount: attrs[.size] as? UInt64
            )
            reloadLocked(forceAll: false, skipLocal: true)
            rebuildGlobalViewLocked(nowTs: nowTs)
        } catch {
            NSLog("WindWhisper: could not save user frequencies")
        }
    }
}

private enum DynamicCommandEngine {
    struct Candidate {
        let text: String
        let comment: String
    }

    private struct MathParser {
        private let chars: [Character]
        private var pos = 0
        private var depth = 0
        private static let maxDepth = 64

        init(_ expr: String) {
            self.chars = Array(expr)
        }

        mutating func evaluate() -> Double? {
            pos = 0
            depth = 0
            guard let val = parseExpression() else { return nil }
            skipSpaces()
            guard pos == chars.count, val.isFinite else { return nil }
            return val
        }

        private mutating func skipSpaces() {
            while pos < chars.count, chars[pos] == " " || chars[pos] == "\t" {
                pos += 1
            }
        }

        private mutating func match(_ ch: Character) -> Bool {
            skipSpaces()
            if pos < chars.count, chars[pos] == ch {
                pos += 1
                return true
            }
            return false
        }

        private mutating func startsModuloOperand() -> Bool {
            skipSpaces()
            guard pos < chars.count else { return false }
            let c = chars[pos]
            return (c >= "0" && c <= "9") || c == "." || c == "(" || (c.isASCII && c.isLetter)
        }

        private mutating func startsImplicitMultiply() -> Bool {
            skipSpaces()
            guard pos < chars.count else { return false }
            let c = chars[pos]
            return c == "(" || (c.isASCII && c.isLetter)
        }

        private mutating func parseExpression() -> Double? {
            depth += 1
            guard depth <= Self.maxDepth else { return nil }
            defer { depth -= 1 }
            guard var lhs = parseTerm() else { return nil }
            while true {
                if match("+") {
                    guard let rhs = parseTerm() else { return nil }
                    lhs += rhs
                } else if match("-") {
                    guard let rhs = parseTerm() else { return nil }
                    lhs -= rhs
                } else {
                    break
                }
            }
            return lhs.isFinite ? lhs : nil
        }

        private mutating func parseTerm() -> Double? {
            guard var lhs = parseUnary() else { return nil }
            while true {
                if match("*") {
                    guard let rhs = parseUnary() else { return nil }
                    lhs *= rhs
                } else if match("/") {
                    guard let rhs = parseUnary(), rhs != 0 else { return nil }
                    lhs /= rhs
                } else if match("%") {
                    if startsModuloOperand() {
                        guard let rhs = parseUnary(), rhs != 0 else { return nil }
                        lhs = lhs.truncatingRemainder(dividingBy: rhs)
                    } else {
                        lhs /= 100.0
                    }
                } else if startsImplicitMultiply() {
                    guard let rhs = parseUnary() else { return nil }
                    lhs *= rhs
                } else {
                    break
                }
            }
            return lhs.isFinite ? lhs : nil
        }

        private mutating func parseUnary() -> Double? {
            if match("+") { return parseUnary() }
            if match("-") {
                guard let val = parseUnary() else { return nil }
                return -val
            }
            return parsePower()
        }

        private mutating func parsePower() -> Double? {
            guard var base = parsePostfix() else { return nil }
            if match("^") {
                guard let expVal = parseUnary() else { return nil }
                base = pow(base, expVal)
                guard base.isFinite else { return nil }
            }
            return base
        }

        private mutating func parsePostfix() -> Double? {
            guard var val = parsePrimary() else { return nil }
            while true {
                skipSpaces()
                if pos < chars.count, chars[pos] == "%" {
                    let saved = pos
                    pos += 1
                    let binaryMod = startsModuloOperand()
                    pos = saved
                    if binaryMod { break }
                    pos += 1
                    val /= 100.0
                } else {
                    break
                }
            }
            return val
        }

        private mutating func parsePrimary() -> Double? {
            skipSpaces()
            guard pos < chars.count else { return nil }
            if chars[pos] == "(" {
                pos += 1
                guard let val = parseExpression(), match(")") else { return nil }
                return val
            }
            let c = chars[pos]
            if (c >= "0" && c <= "9") || c == "." {
                return parseNumber()
            }
            if c.isASCII && c.isLetter {
                return parseIdentifier()
            }
            return nil
        }

        private mutating func parseNumber() -> Double? {
            skipSpaces()
            let start = pos
            if pos + 2 <= chars.count, chars[pos] == "0", chars[pos + 1] == "x" || chars[pos + 1] == "X" {
                pos += 2
                let hexStart = pos
                while pos < chars.count, chars[pos].isHexDigit { pos += 1 }
                guard pos > hexStart, let v = UInt64(String(chars[hexStart..<pos]), radix: 16) else { return nil }
                return Double(v)
            }
            if pos + 2 <= chars.count, chars[pos] == "0", chars[pos + 1] == "b" || chars[pos + 1] == "B" {
                pos += 2
                let binStart = pos
                while pos < chars.count, chars[pos] == "0" || chars[pos] == "1" { pos += 1 }
                guard pos > binStart, let v = UInt64(String(chars[binStart..<pos]), radix: 2) else { return nil }
                return Double(v)
            }
            var sawDigit = false
            while pos < chars.count, chars[pos] >= "0", chars[pos] <= "9" {
                sawDigit = true
                pos += 1
            }
            if pos < chars.count, chars[pos] == "." {
                pos += 1
                while pos < chars.count, chars[pos] >= "0", chars[pos] <= "9" {
                    sawDigit = true
                    pos += 1
                }
            }
            guard sawDigit else { return nil }
            if pos < chars.count, chars[pos] == "e" || chars[pos] == "E" {
                let expPos = pos
                pos += 1
                if pos < chars.count, chars[pos] == "+" || chars[pos] == "-" { pos += 1 }
                var expDigits = 0
                while pos < chars.count, chars[pos] >= "0", chars[pos] <= "9" {
                    pos += 1
                    expDigits += 1
                }
                if expDigits == 0 { pos = expPos }
            }
            guard let val = Double(String(chars[start..<pos])), val.isFinite else { return nil }
            return val
        }

        private mutating func parseIdentifier() -> Double? {
            skipSpaces()
            let start = pos
            while pos < chars.count, chars[pos].isASCII, chars[pos].isLetter || chars[pos].isNumber {
                pos += 1
            }
            let name = String(chars[start..<pos]).lowercased()
            if name == "pi" { return Double.pi }
            if name == "e" { return M_E }
            guard match("(") else { return nil }
            var args = [Double]()
            if !match(")") {
                while true {
                    guard let arg = parseExpression() else { return nil }
                    args.append(arg)
                    if match(",") { continue }
                    if match(")") { break }
                    return nil
                }
            }
            if args.count == 1 {
                let x = args[0]
                let res: Double?
                switch name {
                case "sqrt": res = x >= 0 ? sqrt(x) : nil
                case "abs": res = abs(x)
                case "sin": res = sin(x)
                case "cos": res = cos(x)
                case "tan": res = tan(x)
                case "ln": res = x > 0 ? log(x) : nil
                case "log": res = x > 0 ? log10(x) : nil
                case "log2": res = x > 0 ? log2(x) : nil
                case "exp": res = exp(x)
                case "floor": res = floor(x)
                case "ceil": res = ceil(x)
                case "round": res = Foundation.round(x)
                default: res = nil
                }
                guard let res, res.isFinite else { return nil }
                return res
            }
            if args.count == 2 {
                let res: Double?
                switch name {
                case "pow": res = pow(args[0], args[1])
                case "max": res = Swift.max(args[0], args[1])
                case "min": res = Swift.min(args[0], args[1])
                default: res = nil
                }
                guard let res, res.isFinite else { return nil }
                return res
            }
            return nil
        }
    }

    static func formatPlainNumber(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        let v = abs(value) < 1e-12 ? 0.0 : value
        let absVal = abs(v)
        var out: String
        if absVal >= 1e15 || (absVal > 0 && absVal < 1e-9) {
            out = String(format: "%.10g", locale: Locale(identifier: "en_US_POSIX"), v)
        } else {
            out = String(format: "%.10f", locale: Locale(identifier: "en_US_POSIX"), v)
            if out.contains(".") {
                while out.last == "0" { out.removeLast() }
                if out.last == "." { out.removeLast() }
            }
        }
        return out == "-0" ? "0" : out
    }

    static func formatGroupedNumber(_ plain: String) -> String? {
        guard !plain.isEmpty, !plain.contains("e"), !plain.contains("E") else { return nil }
        let isNeg = plain.hasPrefix("-")
        let body = isNeg ? String(plain.dropFirst()) : plain
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let intPart = String(parts[0])
        guard intPart.count >= 4 else { return nil }
        var grouped = ""
        for (idx, ch) in intPart.enumerated() {
            if idx > 0 && (intPart.count - idx) % 3 == 0 { grouped.append(",") }
            grouped.append(ch)
        }
        if parts.count == 2 { grouped += "." + parts[1] }
        return (isNeg ? "-" : "") + grouped
    }

    static func formatChineseCurrency(_ value: Double) -> String? {
        guard value.isFinite, value >= 0, value < 1e12 else { return nil }
        let totalCents = Int64((value * 100.0).rounded())
        guard totalCents >= 0 else { return nil }
        if totalCents == 0 { return "零元整" }

        let digits = ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"]
        let units = ["", "拾", "佰", "仟"]
        let sections = ["", "万", "亿"]

        let yuan = totalCents / 100
        let jiao = Int((totalCents / 10) % 10)
        let fen = Int(totalCents % 10)

        var out = ""
        if yuan > 0 {
            var secs = [Int]()
            var rem = yuan
            while rem > 0 {
                secs.append(Int(rem % 10000))
                rem /= 10000
            }
            var needZero = false
            for idx in stride(from: secs.count - 1, through: 0, by: -1) {
                let sec = secs[idx]
                if sec == 0 {
                    needZero = true
                    continue
                }
                if needZero || (!out.isEmpty && sec < 1000) {
                    out += "零"
                }
                needZero = false
                let d = [sec % 10, (sec / 10) % 10, (sec / 100) % 10, (sec / 1000) % 10]
                var secZero = false
                for pos in stride(from: 3, through: 0, by: -1) {
                    if d[pos] == 0 {
                        if pos < 3 && (pos + 1...3).contains(where: { d[$0] != 0 }) {
                            secZero = true
                        }
                    } else {
                        if secZero {
                            out += "零"
                            secZero = false
                        }
                        out += digits[d[pos]] + units[pos]
                    }
                }
                out += sections[idx]
                if sec % 10 == 0 { needZero = true }
            }
            out += "元"
        }

        if jiao == 0 && fen == 0 {
            out += "整"
        } else {
            if jiao == 0 {
                if yuan > 0 { out += "零" }
            } else {
                out += digits[jiao] + "角"
            }
            if fen > 0 {
                out += digits[fen] + "分"
            }
        }
        return out
    }

    static func evaluateCalculatorExpression(_ rawExpr: String) -> [Candidate] {
        let expr = rawExpr.trimmingCharacters(in: .whitespaces)
        guard !expr.isEmpty else { return [] }
        var parser = MathParser(expr)
        guard let value = parser.evaluate() else { return [] }
        let plain = formatPlainNumber(value)
        guard !plain.isEmpty else { return [] }

        var out = [Candidate]()
        var seen = Set<String>()
        func push(_ text: String?, _ comment: String) {
            guard let text, !text.isEmpty, seen.insert(text).inserted else { return }
            out.append(Candidate(text: text, comment: comment))
        }

        push(plain, "= \(expr)")
        push("\(expr)=\(plain)", "算式")
        if abs(value) >= 1000 {
            push(formatGroupedNumber(plain), "千分位")
        }
        if value >= 0 && value < 1e12 {
            push(formatChineseCurrency(value), "人民币大写")
        }
        if value >= 0 && value <= 281474976710655.0 && floor(value) == value {
            push("0x" + String(UInt64(value), radix: 16, uppercase: true), "十六进制")
        }
        return out
    }

    private static let allCommandNames = [
        "date", "rq", "time", "sj", "now", "dt", "ts", "week", "xq", "iso",
        "uuid", "rand", "pwd", "arrow", "jt", "math", "fh", "check", "dg",
        "num", "help",
    ]

    static func hasPrefixCommandMatch(_ rawCmd: String) -> Bool {
        let cmd = rawCmd.lowercased()
        if cmd.isEmpty { return true }
        return allCommandNames.contains { $0.hasPrefix(cmd) }
    }

    static func evaluatePrefixCommand(
        _ rawCmd: String,
        asciiPunct: Bool,
        fullShape: Bool,
        now: Date = Date()
    ) -> [Candidate] {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday, .yearForWeekOfYear, .weekOfYear], from: now)
        let y = c.year ?? 2026, m = c.month ?? 1, d = c.day ?? 1
        let hh = c.hour ?? 0, mm = c.minute ?? 0, ss = c.second ?? 0
        let wday = ((c.weekday ?? 1) - 1) % 7

        let posix = Locale(identifier: "en_US_POSIX")
        let dateDash = String(format: "%04d-%02d-%02d", locale: posix, y, m, d)
        let dateSlash = String(format: "%04d/%02d/%02d", locale: posix, y, m, d)
        let dateZh = String(format: "%04d年%02d月%02d日", locale: posix, y, m, d)
        let dateCompact = String(format: "%04d%02d%02d", locale: posix, y, m, d)
        let timeFull = String(format: "%02d:%02d:%02d", locale: posix, hh, mm, ss)
        let timeShort = String(format: "%02d:%02d", locale: posix, hh, mm)
        let timeZh = String(format: "%02d时%02d分%02d秒", locale: posix, hh, mm, ss)
        let fileTs = "\(dateCompact)_\(String(format: "%02d%02d%02d", locale: posix, hh, mm, ss))"

        let tzSec = TimeZone.current.secondsFromGMT(for: now)
        let tzSign = tzSec >= 0 ? "+" : "-"
        let tzAbs = abs(tzSec) / 60
        let tzStr = String(format: "%@%02d:%02d", locale: posix, tzSign, tzAbs / 60, tzAbs % 60)
        let isoLocal = "\(dateDash)T\(timeFull)\(tzStr)"

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let uc = utcCal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let isoUtc = String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", locale: posix,
                            uc.year ?? y, uc.month ?? m, uc.day ?? d,
                            uc.hour ?? hh, uc.minute ?? mm, uc.second ?? ss)

        let unixSec = Int64(now.timeIntervalSince1970)
        let unixMs = Int64(now.timeIntervalSince1970 * 1000.0)
        let weeksZh = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        let weeksShort = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weeksEn = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let isoWeek = String(format: "%04d-W%02d", locale: posix, c.yearForWeekOfYear ?? y, c.weekOfYear ?? 1)

        func randomChars(_ alphabet: String, count: Int) -> String {
            let pool = Array(alphabet)
            return String((0..<count).compactMap { _ in pool.randomElement() })
        }

        func forCommand(_ name: String) -> [Candidate] {
            switch name {
            case "date", "rq":
                return [
                    Candidate(text: dateDash, comment: "ISO 日期"),
                    Candidate(text: dateSlash, comment: "斜杠日期"),
                    Candidate(text: dateZh, comment: "中文日期"),
                    Candidate(text: dateCompact, comment: "紧凑日期"),
                ]
            case "time", "sj":
                return [
                    Candidate(text: timeFull, comment: "24小时制"),
                    Candidate(text: timeShort, comment: "时:分"),
                    Candidate(text: timeZh, comment: "中文时间"),
                ]
            case "now", "dt":
                return [
                    Candidate(text: "\(dateDash) \(timeFull)", comment: "日期时间"),
                    Candidate(text: isoLocal, comment: "ISO 8601"),
                    Candidate(text: isoUtc, comment: "UTC ISO"),
                    Candidate(text: fileTs, comment: "文件名时间戳"),
                ]
            case "ts":
                return [
                    Candidate(text: "\(unixSec)", comment: "秒级 Unix"),
                    Candidate(text: "\(unixMs)", comment: "毫秒级 Unix"),
                ]
            case "week", "xq":
                return [
                    Candidate(text: weeksZh[wday], comment: "星期"),
                    Candidate(text: weeksShort[wday], comment: "简称"),
                    Candidate(text: weeksEn[wday], comment: "English"),
                    Candidate(text: isoWeek, comment: "ISO 周数"),
                ]
            case "iso":
                return [
                    Candidate(text: isoLocal, comment: "本地 ISO 8601"),
                    Candidate(text: isoUtc, comment: "UTC ISO 8601"),
                ]
            case "uuid":
                let lower = UUID().uuidString.lowercased()
                return [
                    Candidate(text: lower, comment: "UUID v4 小写"),
                    Candidate(text: lower.uppercased(), comment: "UUID v4 大写"),
                    Candidate(text: lower.replacingOccurrences(of: "-", with: ""), comment: "无连字符"),
                ]
            case "rand":
                return [
                    Candidate(text: randomChars("0123456789", count: 6), comment: "6位随机数字"),
                    Candidate(text: "\(Int.random(in: 0...99))", comment: "0-99 随机数"),
                    Candidate(text: randomChars("0123456789abcdef", count: 8), comment: "8位 Hex"),
                    Candidate(text: randomChars("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz", count: 16), comment: "16位随机串"),
                ]
            case "pwd":
                let strong = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!@#$%^&*-_+="
                let alnum = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                return [
                    Candidate(text: randomChars(strong, count: 16), comment: "16位强密码"),
                    Candidate(text: randomChars(strong, count: 24), comment: "24位强密码"),
                    Candidate(text: randomChars(alnum, count: 12), comment: "12位字母数字"),
                ]
            case "arrow", "jt":
                return [
                    Candidate(text: "→", comment: "右箭头"), Candidate(text: "←", comment: "左箭头"),
                    Candidate(text: "↑", comment: "上箭头"), Candidate(text: "↓", comment: "下箭头"),
                    Candidate(text: "↔", comment: "双向"), Candidate(text: "⇒", comment: "推导"),
                    Candidate(text: "⇐", comment: "反向推导"), Candidate(text: "⇔", comment: "等价"),
                ]
            case "math", "fh":
                return [
                    Candidate(text: "×", comment: "乘"), Candidate(text: "÷", comment: "除"),
                    Candidate(text: "±", comment: "正负"), Candidate(text: "≠", comment: "不等"),
                    Candidate(text: "≤", comment: "小于等于"), Candidate(text: "≥", comment: "大于等于"),
                    Candidate(text: "≈", comment: "约等"), Candidate(text: "∞", comment: "无穷"),
                    Candidate(text: "√", comment: "根号"), Candidate(text: "π", comment: "圆周率"),
                ]
            case "check", "dg":
                return [
                    Candidate(text: "✅", comment: "通过"), Candidate(text: "❌", comment: "拒绝"),
                    Candidate(text: "⚠️", comment: "警告"), Candidate(text: "✓", comment: "对勾"),
                    Candidate(text: "✗", comment: "叉号"), Candidate(text: "★", comment: "实星"),
                    Candidate(text: "☆", comment: "空星"), Candidate(text: "•", comment: "圆点"),
                ]
            case "num":
                return [
                    Candidate(text: "①", comment: "1"), Candidate(text: "②", comment: "2"),
                    Candidate(text: "③", comment: "3"), Candidate(text: "④", comment: "4"),
                    Candidate(text: "⑤", comment: "5"), Candidate(text: "⑥", comment: "6"),
                    Candidate(text: "⑦", comment: "7"), Candidate(text: "⑧", comment: "8"),
                    Candidate(text: "⑨", comment: "9"), Candidate(text: "⑩", comment: "10"),
                ]
            case "help":
                return [
                    Candidate(text: "=1024*16", comment: "实时计算器"),
                    Candidate(text: ";date", comment: "当前日期"),
                    Candidate(text: ";time", comment: "当前时间"),
                    Candidate(text: ";now", comment: "日期时间"),
                    Candidate(text: ";ts", comment: "Unix 时间戳"),
                    Candidate(text: ";week", comment: "星期与周数"),
                    Candidate(text: ";uuid", comment: "随机 UUID"),
                    Candidate(text: ";rand", comment: "随机数/串"),
                    Candidate(text: ";pwd", comment: "随机密码"),
                    Candidate(text: ";arrow", comment: "箭头符号"),
                    Candidate(text: ";math", comment: "数学符号"),
                    Candidate(text: ";check", comment: "勾选/状态符号"),
                    Candidate(text: ";num", comment: "带圈数字 ①-⑩"),
                ]
            default:
                return []
            }
        }

        let cmd = rawCmd.lowercased()
        if cmd.isEmpty {
            let semicolon = (asciiPunct && !fullShape) ? ";" : "；"
            return [
                Candidate(text: semicolon, comment: "分号 (输入 ;date ;ts ;uuid ;help)"),
                Candidate(text: dateDash, comment: ";date 日期"),
                Candidate(text: "\(unixSec)", comment: ";ts 时间戳"),
                Candidate(text: UUID().uuidString.lowercased(), comment: ";uuid"),
                Candidate(text: timeFull, comment: ";time 时间"),
            ]
        }

        let exact = forCommand(cmd)
        if !exact.isEmpty { return exact }

        let ordered = [
            "date", "time", "now", "ts", "week", "iso", "uuid", "rand", "pwd",
            "arrow", "math", "check", "num", "help", "rq", "sj", "dt", "xq", "jt", "fh", "dg",
        ]
        var out = [Candidate]()
        var seen = Set<String>()
        for name in ordered where name.hasPrefix(cmd) {
            guard let first = forCommand(name).first, seen.insert(first.text).inserted else { continue }
            out.append(Candidate(text: first.text, comment: ";\(name) \(first.comment)"))
        }
        return out
    }
}

#if os(macOS)
private final class NativeTranslationGlossary: @unchecked Sendable {
    struct Entry: Sendable {
        let items: [(english: String, phonetic: String?)]
        let firstPlain: String
        let firstWithPhonetic: String
    }

    private let url: URL
    private let lock = NSLock()
    private var loaded = false
    private var table = [String: Entry]()

    init(url: URL) {
        self.url = url
    }

    private func ensureLoaded() -> [String: Entry] {
        lock.lock()
        defer { lock.unlock() }
        if loaded {
            return table
        }
        loaded = true
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8)
        else {
            return table
        }
        var parsed = [String: Entry]()
        for rawLine in content.split(whereSeparator: \.isNewline) {
            if rawLine.isEmpty || rawLine.hasPrefix("#") { continue }
            let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 2, !cols[0].isEmpty, !cols[1].isEmpty else { continue }
            let zh = String(cols[0])
            let ens = cols[1].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let ipas = cols.count >= 3
                ? cols[2].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                : []
            var items = [(english: String, phonetic: String?)]()
            items.reserveCapacity(ens.count)
            for (idx, en) in ens.enumerated() where !en.isEmpty {
                let rawIpa = idx < ipas.count ? ipas[idx] : ""
                items.append((english: en, phonetic: rawIpa.isEmpty ? nil : rawIpa))
            }
            guard let first = items.first else { continue }
            let withPhonetic = first.phonetic.map { "\(first.english) /\($0)/" } ?? first.english
            parsed[zh] = Entry(items: items, firstPlain: first.english, firstWithPhonetic: withPhonetic)
        }
        table = parsed
        return table
    }

    func preloadAsync() {
        lock.lock()
        let alreadyLoaded = loaded
        lock.unlock()
        guard !alreadyLoaded else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = self.ensureLoaded()
        }
    }

    func firstGloss(for simplifiedText: String, includePhonetic: Bool) -> String? {
        guard !simplifiedText.isEmpty,
              let entry = ensureLoaded()[simplifiedText]
        else {
            return nil
        }
        return includePhonetic ? entry.firstWithPhonetic : entry.firstPlain
    }

    func lookup(for text: String) -> [(text: String, phonetic: String?)] {
        let simplified = text.applyingTransform(StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? text
        guard let entry = ensureLoaded()[simplified] else {
            return []
        }
        return entry.items.map { (text: $0.english, phonetic: $0.phonetic) }
    }
}
#endif

final class InputService: @unchecked Sendable {
    let paths: InputServicePaths
    let version = "native-1.0"
    fileprivate let dictionary: NativeDictionary
    fileprivate let candidateLimit: Int?
    fileprivate let userFrequency: NativeUserFrequency
#if os(macOS)
    fileprivate let glossary: NativeTranslationGlossary
#endif
    private let lock = NSLock()
    private var activeSessions = 0

    init(
        paths: InputServicePaths,
        enabledSchemas: Set<FengYuSchema> = Set(FengYuSchema.allCases),
        candidateLimit: Int? = 100,
        minLogLevel: Int32 = 2,
        deviceId: String? = nil,
        nowProvider: (@Sendable () -> Int64)? = nil
    ) throws {
        self.paths = paths
        self.candidateLimit = candidateLimit.map { max(1, $0) }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: paths.userData, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        if let customWords = paths.customWords,
           customWords.deletingLastPathComponent() == paths.userData,
           !fileManager.fileExists(atPath: customWords.path) {
            try "# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除\n".write(to: customWords, atomically: true, encoding: .utf8)
        }
        if let nowProvider {
            userFrequency = NativeUserFrequency(userData: paths.userData, deviceId: deviceId, nowProvider: nowProvider)
        } else {
            userFrequency = NativeUserFrequency(userData: paths.userData, deviceId: deviceId)
        }
        dictionary = try NativeDictionary(
            sharedData: paths.sharedData,
            customWords: paths.customWords,
            enabledSchemas: enabledSchemas,
            buildsRankedIndexes: candidateLimit == nil
        )
#if os(macOS)
        glossary = NativeTranslationGlossary(
            url: paths.sharedData.appendingPathComponent("zh-en.tsv")
        )
#endif
        _ = minLogLevel
    }

    static func currentDeviceId() -> String {
        NativeUserFrequency.defaultDeviceId()
    }

    var userFrequencyLocalShardURL: URL {
        userFrequency.localShardURL
    }

    func reloadUserFrequency() {
        userFrequency.reload(forceAll: true)
    }

#if os(macOS)
    func preloadTranslationGlossary() {
        glossary.preloadAsync()
    }
#endif

#if os(iOS)
    func reloadCustomWords() throws {
        guard let customWords = paths.customWords else { return }
        try dictionary.reloadCustomWords(at: customWords)
    }

#endif
    func makeSession() throws -> InputSession {
        lock.lock()
        activeSessions += 1
        lock.unlock()
        return InputSession(service: self)
    }

    fileprivate func sessionDidClose() {
        lock.lock()
        activeSessions = max(0, activeSessions - 1)
        lock.unlock()
    }

    func diagnostics() -> InputEngineDiagnostics? {
        lock.lock()
        let count = activeSessions
        lock.unlock()
        return InputEngineDiagnostics(
            activeSessionCount: count,
            snapshotAllocationCount: 0,
            residentMemoryBytes: 0
        )
    }
}

final class InputSession: @unchecked Sendable {
    struct CompositionContextInfo: Sendable {
        let schema: FengYuSchema
        let buffer: String
        let queryGeneration: UInt64
        let isTraditional: Bool
        let isSpecialMode: Bool
        let candidates: [String]
        let firstCandidateIsCustom: Bool
        let pinyinUnits: [(kind: String, syllable: String)]
    }

    private struct SessionCandidate {
        let text: String
        let sourceText: String
        let comment: String?
        var isRecommended: Bool = false
    }

    private enum Key {
        static let backspace: Int32 = 0xFF08
        static let tab: Int32 = 0xFF09
        static let `return`: Int32 = 0xFF0D
        static let escape: Int32 = 0xFF1B
        static let left: Int32 = 0xFF51
        static let up: Int32 = 0xFF52
        static let right: Int32 = 0xFF53
        static let down: Int32 = 0xFF54
        static let pageUp: Int32 = 0xFF55
        static let pageDown: Int32 = 0xFF56
        static let shiftLeft: Int32 = 0xFFE1
        static let shiftRight: Int32 = 0xFFE2
    }

    private let service: InputService
    private let lock = NSRecursiveLock()
    private var schema: FengYuSchema = .flypy
    private var buffer = ""
    private var candidates = [SessionCandidate]()
    private var candidateCursor: NativeDictionary.CandidateCursor?
    private var convertedCandidateTexts = Set<String>()
    private var hasMoreCandidates = false
    private var queryGeneration: UInt64 = 0
    private var highlightedIndex = 0
    private var pageNumber = 0
    private var reverseLookupMarkerOffset: Int?
    private var pendingCommit: String?
    private var pendingCommitCursorBack = 0
    private var options: [String: Bool] = [
        "ascii_mode": false,
        "full_shape": false,
        "simplification": true,
        "zh_simp": true,
        "zh_trad": false,
        "ascii_punct": false,
        "auto_pair_punct": false,
        "punct_bracket": true,
        "punct_angle": true,
        "punct_backslash": true,
        "punct_caret": true,
        "punct_underscore": true,
        "punct_yuan": false,
        "show_english_gloss": false,
        "show_phonetic": false,
    ]
    private var leftShiftPending = false
    // Last ASCII character that reached the host literally; lets "3." and
    // "12:30" keep half-width separators after a digit.
    private var previousLiteral: Character?
    private var doubleQuoteOpen = false
    private var singleQuoteOpen = false
    private let pageSize = 5
    private let candidateBatchSize = 32

    fileprivate init(service: InputService) {
        self.service = service
    }

    deinit {
        service.sessionDidClose()
    }

    @discardableResult
    func process(keyCode: Int32, modifierMask: Int32 = 0) -> Bool {
#if DEBUG && os(iOS)
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            keyboardPerformanceLogger.notice("KeyboardPerf processMs=\((ProcessInfo.processInfo.systemUptime - started) * 1000, privacy: .public)")
        }
#endif
        lock.lock()
        defer { lock.unlock() }
        pendingCommit = nil
        pendingCommitCursorBack = 0

        if keyCode == Key.shiftLeft {
            if modifierMask & InputEngineModifierMask.release != 0 {
                defer { leftShiftPending = false }
                guard leftShiftPending else { return false }
                self.previousLiteral = nil
                if !buffer.isEmpty {
                    // Shift mode switching commits the literal preedit code;
                    // candidate conversion remains reserved for selection/commit.
                    pendingCommit = buffer
                    clearComposition(keepingCommit: true)
                }
                options["ascii_mode", default: false].toggle()
                return true
            }
            leftShiftPending = true
            return false
        }
        if keyCode == Key.shiftRight { return false }
        leftShiftPending = false

        let previousLiteral = self.previousLiteral
        self.previousLiteral = nil

        if handleOptionShortcut(keyCode: keyCode, modifierMask: modifierMask) { return true }
        if modifierMask & (InputEngineModifierMask.control | InputEngineModifierMask.option) != 0 {
            return false
        }
        if options["ascii_mode"] == true { return false }

        let isCalcMode = buffer.first == "="
        let isCmdMode = buffer.first == ";"
        switch keyCode {
        case Key.backspace:
            if let markerOffset = reverseLookupMarkerOffset, buffer.count == markerOffset {
                reverseLookupMarkerOffset = nil
                updateCandidates()
                return true
            }
            guard !buffer.isEmpty else { return false }
            buffer.removeLast()
            updateCandidates()
            return true
        case Key.escape, Key.tab:
            guard !buffer.isEmpty else { return false }
            clearComposition()
            return true
        case Key.return:
            guard !buffer.isEmpty else { return false }
            if (isCalcMode || isCmdMode), !candidates.isEmpty {
                commitSelectedCandidate()
                return true
            }
            pendingCommit = buffer
            clearComposition(keepingCommit: true)
            return true
        case Key.left, Key.up:
            guard !candidates.isEmpty else { return false }
            highlightedIndex = max(0, highlightedIndex - 1)
            pageNumber = highlightedIndex / pageSize
            return true
        case Key.right, Key.down:
            guard !candidates.isEmpty else { return false }
            highlightedIndex = min(candidates.count - 1, highlightedIndex + 1)
            pageNumber = highlightedIndex / pageSize
            return true
        case Key.pageUp:
            return page(up: true)
        case Key.pageDown:
            return page(up: false)
        case 0x20:
            guard !buffer.isEmpty else { return false }
            commitSelectedCandidate()
            return true
        default:
            break
        }

        if !isCalcMode {
            if keyCode == 0x2D, page(up: true) { return true }
            if keyCode == 0x3D, page(up: false) { return true }
        }

        if keyCode >= 0x31, keyCode <= 0x39, !buffer.isEmpty, !isCalcMode {
            return selectCandidate(at: Int(keyCode - 0x31))
        }
        if let scalar = UnicodeScalar(UInt32(bitPattern: keyCode)) {
            let character = Character(scalar)
            if buffer.isEmpty, character == "=" || character == ";" {
                buffer.append(character)
                updateCandidates()
                return true
            }
            if isCalcMode {
                if character == "=" {
                    if buffer.count == 1 {
                        let eq = options["full_shape"] == true ? "＝" : "="
                        pendingCommit = eq + eq
                        clearComposition(keepingCommit: true)
                        return true
                    }
                    if !candidates.isEmpty {
                        commitSelectedCandidate()
                    } else {
                        pendingCommit = buffer
                        clearComposition(keepingCommit: true)
                    }
                    return true
                }
                let isCalcChar = (character >= "0" && character <= "9") ||
                    character == "." || character == "+" || character == "-" ||
                    character == "*" || character == "/" || character == "%" ||
                    character == "^" || character == "(" || character == ")" ||
                    character == "," || (character.isASCII && character.isLetter)
                if isCalcChar {
                    buffer.append(character)
                    updateCandidates()
                    return true
                }
            }
            if character == "~", schema == .flypy {
                guard !buffer.isEmpty, !candidates.isEmpty else { return false }
                if reverseLookupMarkerOffset == nil {
                    reverseLookupMarkerOffset = buffer.count
                } else {
                    reverseLookupMarkerOffset = nil
                }
                updateCandidates()
                return true
            }
            if character.isASCII, character.isLetter {
                let shifted = modifierMask & InputEngineModifierMask.shift != 0
                if isCmdMode {
                    let candidateCmd = String(buffer.dropFirst()) + String(character).lowercased()
                    if !shifted, DynamicCommandEngine.hasPrefixCommandMatch(candidateCmd) {
                        buffer.append(Character(String(character).lowercased()))
                        updateCandidates()
                        return true
                    }
                    let semicolon = (options["ascii_punct"] == true && options["full_shape"] != true) ? ";" : "；"
                    pendingCommit = semicolon
                    clearComposition(keepingCommit: true)
                    if shifted {
                        pendingCommit = semicolon + String(character).uppercased()
                        return true
                    }
                    buffer = candidateCmd
                    updateCandidates()
                    if schema == .flypy, buffer.count >= 4, candidates.count == 1, !hasMoreCandidates {
                        commitSelectedCandidate()
                    }
                    return true
                }
                if shifted {
                    let uppercase = String(character).uppercased()
                    if !buffer.isEmpty {
                        commitSelectedCandidate(suffix: uppercase)
                    } else {
                        pendingCommit = uppercase
                    }
                    return true
                }
                // A complete Flypy code with ambiguous candidates is committed
                // when the user starts the next syllable, matching the normal
                // continuous-input behavior without requiring Space.
                if schema == .flypy, reverseLookupMarkerOffset == nil,
                    buffer.count >= 4, candidates.count > 1 || hasMoreCandidates
                {
                    commitSelectedCandidate()
                }
                buffer.append(Character(String(character).lowercased()))
                updateCandidates()
                if schema == .flypy, reverseLookupMarkerOffset == nil,
                    buffer.count >= 4, candidates.count == 1, !hasMoreCandidates
                {
                    commitSelectedCandidate()
                }
                return true
            }
            if character == "'", schema == .fullPinyin, !buffer.isEmpty {
                buffer.append(character)
                updateCandidates()
                return true
            }
            let punct = punctuation(
                for: character,
                after: buffer.isEmpty ? previousLiteral : nil
            )
            if punct == nil || punct?.text == String(character) {
                self.previousLiteral = character
            }
            if !buffer.isEmpty {
                commitSelectedCandidate(
                    suffix: punct?.text ?? String(character),
                    cursorBack: punct?.cursorBack ?? 0
                )
                return true
            }
            if let punct {
                pendingCommit = punct.text
                pendingCommitCursorBack = punct.cursorBack
                return true
            }
        }
        return false
    }

    @discardableResult
    func simulate(sequence: String) -> Bool {
        var consumed = false
        for scalar in sequence.unicodeScalars {
            consumed = process(keyCode: Int32(bitPattern: scalar.value)) || consumed
        }
        return consumed
    }

    @discardableResult
    func commitComposition() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return false }
        commitSelectedCandidate()
        return true
    }

    func refreshCandidates() {
        lock.lock()
        defer { lock.unlock() }
        updateCandidates()
    }

    @discardableResult
    func loadMoreCandidates(batchSize: Int = 32, generation: UInt64? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard service.candidateLimit == nil,
              generation == nil || generation == queryGeneration else { return false }
        return appendCandidateBatch(limit: max(1, batchSize))
    }

    /// Tells the session that the host received text without going through it
    /// (keys the engine passed through), so context rules such as "3." and
    /// "12:30" keeping half-width separators still apply. An empty string
    /// clears that context.
    func noteHostText(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        if let last = text.last,
           last.isASCII,
           last.unicodeScalars.count == 1,
           let scalar = last.unicodeScalars.first,
           scalar.value >= 0x20,
           scalar.value <= 0x7E
        {
            previousLiteral = last
        } else {
            previousLiteral = nil
        }
    }

    func clearComposition() {
        lock.lock()
        clearComposition(keepingCommit: false)
        previousLiteral = nil
        lock.unlock()
    }

    @discardableResult
    func selectSchema(identifier: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let selected = FengYuSchema(rawValue: identifier) else { return false }
        schema = selected
        clearComposition(keepingCommit: false)
        return true
    }

    @discardableResult
    func setOption(_ name: String, enabled: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard options[name] != nil else { return false }
        options[name] = enabled
        if name == "ascii_mode" {
            previousLiteral = nil
        }
        if !buffer.isEmpty, ["simplification", "zh_simp", "zh_trad"].contains(name) {
            updateCandidates()
        }
        return true
    }

    func option(_ name: String) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return options[name]
    }

    @discardableResult
    func selectCandidate(at index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let absoluteIndex = pageNumber * pageSize + index
        guard candidates.indices.contains(absoluteIndex) else { return false }
        highlightedIndex = absoluteIndex
        commitSelectedCandidate()
        return true
    }

    @discardableResult
    func selectCandidate(atAbsoluteIndex index: Int, generation: UInt64? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == nil || generation == queryGeneration,
              candidates.indices.contains(index) else { return false }
        highlightedIndex = index
        commitSelectedCandidate()
        return true
    }

    func readSnapshot() throws -> InputSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let commit = pendingCommit
        let commitCursorBack = pendingCommitCursorBack
        pendingCommit = nil
        pendingCommitCursorBack = 0
        let pageStart = service.candidateLimit == nil ? 0 : pageNumber * pageSize
        let pageEnd = service.candidateLimit == nil ? candidates.count : min(pageStart + pageSize, candidates.count)
        let pageCandidates = pageStart < pageEnd ? Array(candidates[pageStart..<pageEnd]) : []
        let compositionText = displayedCompositionText()
        let composition = compositionText.isEmpty ? nil : CompositionSnapshot(
            text: compositionText,
            selectionRange: NSRange(location: compositionText.utf16.count, length: 0),
            cursorPosition: compositionText.utf16.count
        )
        let showGloss = options["show_english_gloss"] == true
            && reverseLookupMarkerOffset == nil
            && buffer.first != "="
            && buffer.first != ";"
        let showPhonetic = options["show_phonetic"] == true
        return InputSnapshot(
            commitText: commit,
            commitCursorBack: commitCursorBack,
            composition: composition,
            menu: MenuSnapshot(
                pageSize: pageSize,
                pageNumber: pageNumber,
                isLastPage: pageEnd >= candidates.count && !hasMoreCandidates,
                highlightedIndex: max(0, highlightedIndex - pageStart),
                candidates: pageCandidates.map { candidate in
                    var resolvedComment = candidate.comment
                    #if os(macOS)
                    if resolvedComment == nil, showGloss {
                        resolvedComment = service.glossary.firstGloss(
                            for: candidate.sourceText,
                            includePhonetic: showPhonetic
                        )
                    }
                    #else
                    _ = showGloss
                    _ = showPhonetic
                    #endif
                    return CandidateSnapshot(
                        text: candidate.text,
                        comment: resolvedComment,
                        isRecommended: candidate.isRecommended
                    )
                },
                hasMoreCandidates: hasMoreCandidates,
                queryGeneration: queryGeneration
            ),
            status: StatusSnapshot(
                schemaIdentifier: schema.rawValue,
                schemaName: schema.displayName,
                isComposing: !compositionText.isEmpty,
                isASCIIMode: options["ascii_mode"] == true,
                isDisabled: false
            )
        )
    }

    struct TranslationTargetCandidate: Sendable {
        let sourceText: String
        let displayText: String
        let generation: UInt64
    }

    func highlightedCandidateForTranslation() -> TranslationTargetCandidate? {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty,
              buffer.first != "=",
              buffer.first != ";",
              candidates.indices.contains(highlightedIndex)
        else {
            return nil
        }
        let target = candidates[highlightedIndex]
        return TranslationTargetCandidate(
            sourceText: target.sourceText,
            displayText: target.text,
            generation: queryGeneration
        )
    }

#if os(macOS)
    func lookupOfflineTranslations(for text: String) -> [(text: String, phonetic: String?)] {
        service.glossary.lookup(for: text)
    }
#endif

    func compositionContextInfo() -> CompositionContextInfo {
        lock.lock()
        defer { lock.unlock() }
        let isSpecial = buffer.isEmpty || buffer.first == "=" || buffer.first == ";"
            || reverseLookupMarkerOffset != nil
        let units = isSpecial
            ? []
            : NativeDictionary.segmentPinyinUnits(buffer: buffer, schema: schema)
        let firstIsCustom = candidates.first.map {
            service.dictionary.isCustomPhrase($0.sourceText, schema: schema)
        } ?? false
        return CompositionContextInfo(
            schema: schema,
            buffer: buffer,
            queryGeneration: queryGeneration,
            isTraditional: options["simplification"] == false,
            isSpecialMode: isSpecial,
            candidates: candidates.map(\.text),
            firstCandidateIsCustom: firstIsCustom,
            pinyinUnits: units
        )
    }

    @discardableResult
    func applyContextualRecommendation(
        text: String,
        insertIfMissing: Bool,
        expectedGeneration: UInt64
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard queryGeneration == expectedGeneration, !buffer.isEmpty, !text.isEmpty else {
            return false
        }
        if let existingIndex = candidates.firstIndex(where: { $0.text == text }) {
            if existingIndex == 0 {
                let alreadyRecommended = candidates[0].isRecommended
                candidates[0].isRecommended = true
                return !alreadyRecommended
            }
            guard highlightedIndex == 0, pageNumber == 0 else {
                return false
            }
            var promoted = candidates.remove(at: existingIndex)
            promoted.isRecommended = true
            candidates.insert(promoted, at: 0)
            highlightedIndex = 0
            pageNumber = 0
            return true
        }
        guard insertIfMissing, highlightedIndex == 0, pageNumber == 0 else {
            return false
        }
        candidates.insert(
            SessionCandidate(
                text: text,
                sourceText: text,
                comment: nil,
                isRecommended: true
            ),
            at: 0
        )
        convertedCandidateTexts.insert(text)
        highlightedIndex = 0
        pageNumber = 0
        return true
    }

    @discardableResult
    func markTopCandidateRecommended(expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard queryGeneration == expectedGeneration, !candidates.isEmpty else {
            return false
        }
        guard !candidates[0].isRecommended else {
            return false
        }
        candidates[0].isRecommended = true
        return true
    }

    func updateCandidates() {
        let transform = scriptTransform
        queryGeneration &+= 1
        candidateCursor = nil
        hasMoreCandidates = false
        candidates.removeAll(keepingCapacity: true)
        convertedCandidateTexts.removeAll(keepingCapacity: true)
        guard !buffer.isEmpty else {
            highlightedIndex = 0
            pageNumber = 0
            return
        }
        if buffer.first == "=" {
            if buffer.count == 1 {
                let eq = options["full_shape"] == true ? "＝" : "="
                candidates = [SessionCandidate(text: eq, sourceText: eq, comment: "计算器 例: =1024*16")]
            } else {
                candidates = DynamicCommandEngine.evaluateCalculatorExpression(String(buffer.dropFirst())).map {
                    SessionCandidate(text: $0.text, sourceText: $0.text, comment: $0.comment)
                }
            }
            highlightedIndex = 0
            pageNumber = 0
            return
        }
        if buffer.first == ";" {
            candidates = DynamicCommandEngine.evaluatePrefixCommand(
                String(buffer.dropFirst()),
                asciiPunct: options["ascii_punct"] == true,
                fullShape: options["full_shape"] == true
            ).map {
                SessionCandidate(text: $0.text, sourceText: $0.text, comment: $0.comment)
            }
            highlightedIndex = 0
            pageNumber = 0
            return
        }
        let frequencies = service.userFrequency.frequencies(schema: schema, code: learningCode)
        if let limit = service.candidateLimit {
            var seen = Set<String>()
            candidates = service.dictionary.candidates(for: buffer, schema: schema, limit: limit, frequencies: frequencies).compactMap { text in
                let converted = convertedText(text, transform: transform)
                guard seen.insert(converted).inserted else { return nil }
                return SessionCandidate(text: converted, sourceText: text, comment: reverseLookupMarkerOffset == nil ? nil
                    : service.dictionary.shapeCodeComment(for: text, matchingPrefix: buffer))
            }
        } else {
            candidateCursor = service.dictionary.makeCandidateCursor(for: buffer, schema: schema, frequencies: frequencies)
            _ = appendCandidateBatch(limit: candidateBatchSize, transform: transform)
        }
        highlightedIndex = 0
        pageNumber = 0
    }

    @discardableResult
    private func appendCandidateBatch(limit: Int, transform suppliedTransform: StringTransform? = nil) -> Bool {
#if DEBUG && os(iOS)
        let started = ProcessInfo.processInfo.systemUptime
        var conversionMs = 0.0
        defer {
            keyboardPerformanceLogger.notice("KeyboardPerf batchMs=\((ProcessInfo.processInfo.systemUptime - started) * 1000, privacy: .public) conversionMs=\(conversionMs, privacy: .public)")
        }
#endif
        guard let candidateCursor, limit > 0 else { return false }
        let transform = suppliedTransform ?? scriptTransform
        var appended = false
        let targetCount = candidates.count + limit
        while candidates.count < targetCount, candidateCursor.hasMore {
            let needed = targetCount - candidates.count
            let values = candidateCursor.next(limit: needed)
            if values.isEmpty { break }
            for text in values {
#if DEBUG && os(iOS)
                let conversionStarted = ProcessInfo.processInfo.systemUptime
#endif
                let converted = convertedText(text, transform: transform)
#if DEBUG && os(iOS)
                conversionMs += (ProcessInfo.processInfo.systemUptime - conversionStarted) * 1000
#endif
                guard convertedCandidateTexts.insert(converted).inserted else { continue }
                let comment = reverseLookupMarkerOffset == nil ? nil
                    : service.dictionary.shapeCodeComment(for: text, matchingPrefix: buffer)
                candidates.append(SessionCandidate(text: converted, sourceText: text, comment: comment))
                appended = true
            }
        }
        hasMoreCandidates = candidateCursor.hasMore
        return appended
    }

    private var scriptTransform: StringTransform {
        StringTransform(rawValue: options["simplification"] == false ? "Hans-Hant" : "Hant-Hans")
    }

    private func convertedText(_ text: String, transform: StringTransform) -> String {
        if service.dictionary.isCustomPhrase(text, schema: schema) { return text }
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    private var learningCode: String {
        // Keep auxiliary lookup selections separate from ordinary spelling.
        let code = buffer.lowercased()
        guard let offset = reverseLookupMarkerOffset else { return code }
        return String(code.prefix(offset)) + "~" + String(code.dropFirst(offset))
    }

    private func commitSelectedCandidate(suffix: String = "", cursorBack: Int = 0) {
        if candidates.indices.contains(highlightedIndex),
           buffer.first != "=", buffer.first != ";" {
            service.userFrequency.record(schema: schema, code: learningCode,
                                         text: candidates[highlightedIndex].sourceText)
        }
        let text = candidates.indices.contains(highlightedIndex)
            ? candidates[highlightedIndex].text
            : buffer
        pendingCommit = text + suffix
        pendingCommitCursorBack = cursorBack
        if suffix.isEmpty {
            previousLiteral = nil
        }
        clearComposition(keepingCommit: true)
    }

    private func clearComposition(keepingCommit: Bool) {
        buffer = ""
        candidates = []
        convertedCandidateTexts.removeAll(keepingCapacity: true)
        candidateCursor = nil
        hasMoreCandidates = false
        queryGeneration &+= 1
        highlightedIndex = 0
        pageNumber = 0
        reverseLookupMarkerOffset = nil
        if !keepingCommit {
            pendingCommit = nil
            pendingCommitCursorBack = 0
        }
    }

    private func page(up: Bool) -> Bool {
        if up {
            guard pageNumber > 0 else { return false }
            pageNumber -= 1
        } else {
            guard (pageNumber + 1) * pageSize < candidates.count else { return false }
            pageNumber += 1
        }
        highlightedIndex = pageNumber * pageSize
        return true
    }

    private func displayedCompositionText() -> String {
        guard let markerOffset = reverseLookupMarkerOffset else { return buffer }
        let insertionIndex = buffer.index(buffer.startIndex, offsetBy: markerOffset)
        var result = buffer
        result.insert("~", at: insertionIndex)
        return result
    }

    private func handleOptionShortcut(keyCode: Int32, modifierMask: Int32) -> Bool {
        let control = modifierMask & InputEngineModifierMask.control != 0
        let shift = modifierMask & InputEngineModifierMask.shift != 0
        if control, keyCode == 106 {
            options["simplification", default: true].toggle()
            options["zh_simp"] = options["simplification"]
            options["zh_trad"] = !(options["simplification"] ?? true)
            if !buffer.isEmpty { updateCandidates() }
            return true
        }
        if control, keyCode == 46 {
            options["ascii_punct", default: false].toggle()
            return true
        }
        if shift, keyCode == 0x20 {
            options["full_shape", default: false].toggle()
            return true
        }
        return false
    }

    private struct PunctuationResult {
        let text: String
        let cursorBack: Int
    }

    /// Chinese punctuation for writing; functional symbols such as `@ # % / $`
    /// stay ASCII unless full-width characters are enabled. `nil` means the key
    /// should reach the host unchanged.
    private func punctuation(for character: Character, after previous: Character?) -> PunctuationResult? {
        guard character.isASCII, let scalar = character.unicodeScalars.first,
            scalar.value >= 0x21, scalar.value <= 0x7E
        else { return nil }
        if options["ascii_punct"] != true {
            if options["full_shape"] != true,
               previous?.isASCII == true, previous?.isNumber == true,
               character == "." || character == ":"
            {
                return PunctuationResult(text: String(character), cursorBack: 0)
            }
            let autoPair = options["auto_pair_punct"] == true
            switch character {
            case "\"":
                if autoPair {
                    doubleQuoteOpen = false
                    return PunctuationResult(text: "\u{201C}\u{201D}", cursorBack: 1)
                }
                doubleQuoteOpen.toggle()
                return PunctuationResult(
                    text: doubleQuoteOpen ? "\u{201C}" : "\u{201D}",
                    cursorBack: 0
                )
            case "'":
                if autoPair {
                    singleQuoteOpen = false
                    return PunctuationResult(text: "\u{2018}\u{2019}", cursorBack: 1)
                }
                singleQuoteOpen.toggle()
                return PunctuationResult(
                    text: singleQuoteOpen ? "\u{2018}" : "\u{2019}",
                    cursorBack: 0
                )
            case "(":
                if autoPair {
                    return PunctuationResult(text: "（）", cursorBack: 1)
                }
                return PunctuationResult(text: "（", cursorBack: 0)
            case "[":
                if options["punct_bracket"] == true {
                    return autoPair
                        ? PunctuationResult(text: "【】", cursorBack: 1)
                        : PunctuationResult(text: "【", cursorBack: 0)
                }
            case "<":
                if options["punct_angle"] == true {
                    return autoPair
                        ? PunctuationResult(text: "《》", cursorBack: 1)
                        : PunctuationResult(text: "《", cursorBack: 0)
                }
            default:
                if let (option, mapped) = Self.optionalPunctuation[character] {
                    if options[option] == true {
                        return PunctuationResult(text: mapped, cursorBack: 0)
                    }
                } else if let mapped = Self.chinesePunctuation[character] {
                    return PunctuationResult(text: mapped, cursorBack: 0)
                }
            }
        }
        if options["full_shape"] == true, let fullWidth = UnicodeScalar(scalar.value + 0xFEE0) {
            return PunctuationResult(text: String(fullWidth), cursorBack: 0)
        }
        return nil
    }

    private static let chinesePunctuation: [Character: String] = [
        ",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；",
        "(": "（", ")": "）",
    ]

    /// Punctuation the user can individually keep as ASCII (or, for `$`, opt
    /// into); keyed by the option that enables the Chinese form.
    private static let optionalPunctuation: [Character: (String, String)] = [
        "[": ("punct_bracket", "【"), "]": ("punct_bracket", "】"),
        "<": ("punct_angle", "《"), ">": ("punct_angle", "》"),
        "\\": ("punct_backslash", "、"), "^": ("punct_caret", "……"),
        "_": ("punct_underscore", "——"), "$": ("punct_yuan", "￥"),
    ]
}

import Foundation

enum FengYuSchema: String, CaseIterable, Sendable {
    case flypy = "flypyShape"
    case flypyPhonetic = "flypyPhonetic"
    case fullPinyin = "fullPinyin"

    var displayName: String {
        switch self {
        case .flypy: "小鹤音形"
        case .flypyPhonetic: "小鹤双拼"
        case .fullPinyin: "风语全拼"
        }
    }
}

enum CandidateOrientation: String, CaseIterable, Sendable {
    case horizontal
    case vertical

    var displayName: String {
        switch self {
        case .horizontal: "横排"
        case .vertical: "竖排"
        }
    }
}

enum CandidateColorScheme: String, CaseIterable, Sendable {
    case system
    case light
    case dark

    var displayName: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
}

enum CandidateLayoutDensity: String, CaseIterable, Sendable {
    case compact
    case standard
    case relaxed

    var displayName: String {
        switch self {
        case .compact: "紧凑"
        case .standard: "标准"
        case .relaxed: "宽松"
        }
    }
}

enum TranslationTargetLanguage: String, CaseIterable, Sendable {
    case en
    case ja
    case ko
    case fr
    case de
    case es
    case ru

    var displayName: String {
        switch self {
        case .en: "英语 (English)"
        case .ja: "日语 (日本語)"
        case .ko: "韩语 (한국어)"
        case .fr: "法语 (Français)"
        case .de: "德语 (Deutsch)"
        case .es: "西班牙语 (Español)"
        case .ru: "俄语 (Русский)"
        }
    }

    var promptLanguageName: String {
        switch self {
        case .en: "English"
        case .ja: "Japanese"
        case .ko: "Korean"
        case .fr: "French"
        case .de: "German"
        case .es: "Spanish"
        case .ru: "Russian"
        }
    }

    var deepLCode: String {
        switch self {
        case .en: "EN-US"
        case .ja: "JA"
        case .ko: "KO"
        case .fr: "FR"
        case .de: "DE"
        case .es: "ES"
        case .ru: "RU"
        }
    }

    var appleLanguageIdentifier: String {
        rawValue
    }
}

enum OnlineTranslationProvider: String, CaseIterable, Sendable {
    case none
    case openAI
    case deepL

    var displayName: String {
        switch self {
        case .none: "不使用在线服务（仅本机）"
        case .openAI: "OpenAI 兼容接口"
        case .deepL: "DeepL / DeepLX"
        }
    }
}

/// Chinese-mode punctuation that can be individually switched between its
/// Chinese form and the plain ASCII key.
enum PunctuationConversion: String, CaseIterable, Sendable {
    case bracket
    case angle
    case backslash
    case caret
    case underscore
    case yuan

    var optionName: String { "punct_\(rawValue)" }

    var displayName: String {
        switch self {
        case .bracket: "[ ] 输出【】"
        case .angle: "< > 输出《》"
        case .backslash: "\\ 输出、"
        case .caret: "^ 输出……"
        case .underscore: "_ 输出——"
        case .yuan: "$ 输出￥"
        }
    }

    static let defaults: Set<PunctuationConversion> = [
        .bracket, .angle, .backslash, .caret, .underscore,
    ]
}

struct FengYuSettingsSnapshot: Equatable, Sendable {
    static let cornerRadiusRange = 0...16
    static let paddingRange = 0...12

    var schema: FengYuSchema
    var usesFullWidth: Bool
    var usesASCIIPunctuation = false
    var autoPairPunctuation = false
    var punctuationConversions = PunctuationConversion.defaults
    var usesSimplifiedChinese: Bool
    var rememberAppInputMode = true
    var contextRecommendationEnabled = true
    var contextSentenceCompositionEnabled = true
    var contextNextWordPredictionEnabled = true
    var showEnglishGloss = false
    var showPhonetic = false
    var candidateTranslationEnabled = false
    var translationTargetLanguage: TranslationTargetLanguage = .en
    var onlineTranslationProvider: OnlineTranslationProvider = .none
    var onlineTranslationEndpoint = ""
    var deepLTranslationEndpoint = ""
    var onlineTranslationModel = ""
    var preferOnlineTranslation = false

    var activeOnlineTranslationEndpoint: String {
        switch onlineTranslationProvider {
        case .none: ""
        case .openAI: onlineTranslationEndpoint
        case .deepL: deepLTranslationEndpoint
        }
    }
    var candidateOrientation: CandidateOrientation
    var colorScheme: CandidateColorScheme
    var candidateLayoutDensity: CandidateLayoutDensity = .standard
    var candidateCornerRadius: Int = 8
    var candidatePadding: Int = 4
    var chineseFontName: String = ""
    var englishFontName: String = ""
    var syncDirectoryPath: String = ""

    static let defaults = FengYuSettingsSnapshot(
        schema: .flypy,
        usesFullWidth: false,
        usesSimplifiedChinese: true,
        candidateOrientation: .horizontal,
        colorScheme: .system
    )

    static func clampedCornerRadius(_ value: Int) -> Int {
        min(max(value, cornerRadiusRange.lowerBound), cornerRadiusRange.upperBound)
    }

    static func clampedPadding(_ value: Int) -> Int {
        min(max(value, paddingRange.lowerBound), paddingRange.upperBound)
    }

    static func normalizedFontName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedSyncDirectoryPath(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedTranslationEndpoint(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedTranslationModel(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func apply(to session: InputSession) throws {
        guard session.selectSchema(identifier: schema.rawValue) else {
            throw InputEngineError.runtime(
                code: -2,
                message: "The selected input schema is unavailable: \(schema.rawValue)"
            )
        }
        let optionsApplied = [
            session.setOption("full_shape", enabled: usesFullWidth),
            session.setOption("ascii_punct", enabled: usesASCIIPunctuation),
            session.setOption("auto_pair_punct", enabled: autoPairPunctuation),
            session.setOption("simplification", enabled: usesSimplifiedChinese),
            session.setOption("zh_trad", enabled: !usesSimplifiedChinese),
            session.setOption("zh_simp", enabled: usesSimplifiedChinese),
            session.setOption("show_english_gloss", enabled: showEnglishGloss),
            session.setOption("show_phonetic", enabled: showPhonetic),
        ].allSatisfy { $0 }
            && PunctuationConversion.allCases.allSatisfy {
                session.setOption($0.optionName, enabled: punctuationConversions.contains($0))
            }
        guard optionsApplied else {
            throw InputEngineError.runtime(
                code: -3,
                message: "Input engine runtime options are unavailable."
            )
        }
    }
}

extension Notification.Name {
    static let fengYuSettingsDidChange = Notification.Name("FengYuSettingsDidChange")
    static let fengYuWillRefreshConfiguration = Notification.Name("FengYuWillRefreshConfiguration")
    static let fengYuDidRefreshConfiguration = Notification.Name("FengYuDidRefreshConfiguration")
}

final class FengYuSettingsStore: @unchecked Sendable {
    static let shared = FengYuSettingsStore()

    private enum Key {
        // v2 keeps the current schema selection isolated from older preference formats.
        static let schema = "settings.schema.v2"
        static let fullWidth = "settings.fullWidth.v1"
        static let asciiPunctuation = "settings.asciiPunctuation.v1"
        static let autoPairPunctuation = "settings.autoPairPunctuation.v1"
        static let punctuationConversions = "settings.punctuationConversions.v1"
        static let simplified = "settings.simplified.v1"
        static let rememberAppInputMode = "settings.rememberAppInputMode.v1"
        static let contextRecommendationEnabled = "settings.contextRecommendation.v1"
        static let contextSentenceCompositionEnabled = "settings.contextSentenceComposition.v1"
        static let contextNextWordPredictionEnabled = "settings.contextNextWordPrediction.v1"
        static let showEnglishGloss = "settings.showEnglishGloss.v1"
        static let showPhonetic = "settings.showPhonetic.v1"
        static let candidateTranslationEnabled = "settings.candidateTranslationEnabled.v1"
        static let translationTargetLanguage = "settings.translationTargetLanguage.v1"
        static let onlineTranslationProvider = "settings.onlineTranslationProvider.v1"
        static let onlineTranslationEndpoint = "settings.onlineTranslationEndpoint.v1"
        static let deepLTranslationEndpoint = "settings.deepLTranslationEndpoint.v1"
        static let onlineTranslationModel = "settings.onlineTranslationModel.v1"
        static let preferOnlineTranslation = "settings.preferOnlineTranslation.v1"
        static let orientation = "settings.candidateOrientation.v1"
        static let colorScheme = "settings.colorScheme.v1"
        static let layoutDensity = "settings.candidateLayoutDensity.v1"
        static let cornerRadius = "settings.candidateCornerRadius.v1"
        static let padding = "settings.candidatePadding.v1"
        static let chineseFontName = "settings.chineseFontName.v1"
        static let englishFontName = "settings.englishFontName.v1"
        static let syncDirectoryPath = InputServicePaths.customSyncDirectoryKey

        static let allKeys = [
            schema,
            fullWidth,
            asciiPunctuation,
            autoPairPunctuation,
            punctuationConversions,
            simplified,
            rememberAppInputMode,
            contextRecommendationEnabled,
            contextSentenceCompositionEnabled,
            contextNextWordPredictionEnabled,
            showEnglishGloss,
            showPhonetic,
            candidateTranslationEnabled,
            translationTargetLanguage,
            onlineTranslationProvider,
            onlineTranslationEndpoint,
            deepLTranslationEndpoint,
            onlineTranslationModel,
            preferOnlineTranslation,
            orientation,
            colorScheme,
            layoutDensity,
            cornerRadius,
            padding,
            chineseFontName,
            englishFontName,
            syncDirectoryPath,
        ]
    }

    private let lock = NSLock()
    private let defaults: UserDefaults

    init(defaults: UserDefaults? = nil, legacyDefaults: [UserDefaults]? = nil) {
        if let defaults {
            self.defaults = defaults
            migrateLegacyValues(from: legacyDefaults ?? [])
        } else {
            self.defaults =
                UserDefaults(suiteName: InputSourceMetadata.persistentDataIdentifier)
                ?? .standard
            migrateLegacyValues(from: legacyDefaults ?? [])
        }
    }

    private func migrateLegacyValues(from legacyDefaults: [UserDefaults]) {
        for key in Key.allKeys where defaults.object(forKey: key) == nil {
            guard let value = legacyDefaults.lazy.compactMap({ $0.object(forKey: key) }).first else {
                continue
            }
            defaults.set(value, forKey: key)
        }
    }

    var snapshot: FengYuSettingsSnapshot {
        lock.fengYuWithLock {
            unlockedSnapshot()
        }
    }

    func update(_ transform: (inout FengYuSettingsSnapshot) -> Void) {
        let changed = lock.fengYuWithLock {
            let oldValue = unlockedSnapshot()
            var newValue = oldValue
            transform(&newValue)
            newValue.candidateCornerRadius = FengYuSettingsSnapshot.clampedCornerRadius(
                newValue.candidateCornerRadius
            )
            newValue.candidatePadding = FengYuSettingsSnapshot.clampedPadding(
                newValue.candidatePadding
            )
            newValue.chineseFontName = FengYuSettingsSnapshot.normalizedFontName(
                newValue.chineseFontName
            )
            newValue.englishFontName = FengYuSettingsSnapshot.normalizedFontName(
                newValue.englishFontName
            )
            newValue.syncDirectoryPath = FengYuSettingsSnapshot.normalizedSyncDirectoryPath(
                newValue.syncDirectoryPath
            )
            newValue.onlineTranslationEndpoint = FengYuSettingsSnapshot.normalizedTranslationEndpoint(
                newValue.onlineTranslationEndpoint
            )
            newValue.deepLTranslationEndpoint = FengYuSettingsSnapshot.normalizedTranslationEndpoint(
                newValue.deepLTranslationEndpoint
            )
            newValue.onlineTranslationModel = FengYuSettingsSnapshot.normalizedTranslationModel(
                newValue.onlineTranslationModel
            )
            guard newValue != oldValue else {
                return false
            }
            write(newValue)
            return true
        }
        if changed {
            NotificationCenter.default.post(name: .fengYuSettingsDidChange, object: self)
        }
    }

    func reset(preservingSyncDirectory: Bool = false) {
        let changed = lock.fengYuWithLock {
            let before = unlockedSnapshot()
            for key in Key.allKeys {
                if preservingSyncDirectory, key == Key.syncDirectoryPath {
                    continue
                }
                defaults.removeObject(forKey: key)
            }
            return unlockedSnapshot() != before
        }
        if changed {
            NotificationCenter.default.post(name: .fengYuSettingsDidChange, object: self)
        }
    }

    private func unlockedSnapshot() -> FengYuSettingsSnapshot {
        FengYuSettingsSnapshot(
            schema: enumValue(FengYuSchema.self, forKey: Key.schema)
                ?? FengYuSettingsSnapshot.defaults.schema,
            usesFullWidth: boolValue(forKey: Key.fullWidth)
                ?? FengYuSettingsSnapshot.defaults.usesFullWidth,
            usesASCIIPunctuation: boolValue(forKey: Key.asciiPunctuation)
                ?? FengYuSettingsSnapshot.defaults.usesASCIIPunctuation,
            autoPairPunctuation: boolValue(forKey: Key.autoPairPunctuation)
                ?? FengYuSettingsSnapshot.defaults.autoPairPunctuation,
            punctuationConversions: punctuationConversions(),
            usesSimplifiedChinese: boolValue(forKey: Key.simplified)
                ?? FengYuSettingsSnapshot.defaults.usesSimplifiedChinese,
            rememberAppInputMode: boolValue(forKey: Key.rememberAppInputMode)
                ?? FengYuSettingsSnapshot.defaults.rememberAppInputMode,
            contextRecommendationEnabled: boolValue(forKey: Key.contextRecommendationEnabled)
                ?? FengYuSettingsSnapshot.defaults.contextRecommendationEnabled,
            contextSentenceCompositionEnabled: boolValue(forKey: Key.contextSentenceCompositionEnabled)
                ?? FengYuSettingsSnapshot.defaults.contextSentenceCompositionEnabled,
            contextNextWordPredictionEnabled: boolValue(forKey: Key.contextNextWordPredictionEnabled)
                ?? FengYuSettingsSnapshot.defaults.contextNextWordPredictionEnabled,
            showEnglishGloss: boolValue(forKey: Key.showEnglishGloss)
                ?? FengYuSettingsSnapshot.defaults.showEnglishGloss,
            showPhonetic: boolValue(forKey: Key.showPhonetic)
                ?? FengYuSettingsSnapshot.defaults.showPhonetic,
            candidateTranslationEnabled: boolValue(forKey: Key.candidateTranslationEnabled)
                ?? FengYuSettingsSnapshot.defaults.candidateTranslationEnabled,
            translationTargetLanguage: enumValue(
                TranslationTargetLanguage.self,
                forKey: Key.translationTargetLanguage
            ) ?? FengYuSettingsSnapshot.defaults.translationTargetLanguage,
            onlineTranslationProvider: enumValue(
                OnlineTranslationProvider.self,
                forKey: Key.onlineTranslationProvider
            ) ?? FengYuSettingsSnapshot.defaults.onlineTranslationProvider,
            onlineTranslationEndpoint: FengYuSettingsSnapshot.normalizedTranslationEndpoint(
                defaults.string(forKey: Key.onlineTranslationEndpoint)
                    ?? FengYuSettingsSnapshot.defaults.onlineTranslationEndpoint
            ),
            deepLTranslationEndpoint: FengYuSettingsSnapshot.normalizedTranslationEndpoint(
                defaults.string(forKey: Key.deepLTranslationEndpoint)
                    ?? FengYuSettingsSnapshot.defaults.deepLTranslationEndpoint
            ),
            onlineTranslationModel: FengYuSettingsSnapshot.normalizedTranslationModel(
                defaults.string(forKey: Key.onlineTranslationModel)
                    ?? FengYuSettingsSnapshot.defaults.onlineTranslationModel
            ),
            preferOnlineTranslation: boolValue(forKey: Key.preferOnlineTranslation)
                ?? FengYuSettingsSnapshot.defaults.preferOnlineTranslation,
            candidateOrientation: enumValue(CandidateOrientation.self, forKey: Key.orientation)
                ?? FengYuSettingsSnapshot.defaults.candidateOrientation,
            colorScheme: enumValue(CandidateColorScheme.self, forKey: Key.colorScheme)
                ?? FengYuSettingsSnapshot.defaults.colorScheme,
            candidateLayoutDensity: enumValue(CandidateLayoutDensity.self, forKey: Key.layoutDensity)
                ?? FengYuSettingsSnapshot.defaults.candidateLayoutDensity,
            candidateCornerRadius: intValue(forKey: Key.cornerRadius)
                .map(FengYuSettingsSnapshot.clampedCornerRadius)
                ?? FengYuSettingsSnapshot.defaults.candidateCornerRadius,
            candidatePadding: intValue(forKey: Key.padding)
                .map(FengYuSettingsSnapshot.clampedPadding)
                ?? FengYuSettingsSnapshot.defaults.candidatePadding,
            chineseFontName: FengYuSettingsSnapshot.normalizedFontName(
                defaults.string(forKey: Key.chineseFontName)
                    ?? FengYuSettingsSnapshot.defaults.chineseFontName
            ),
            englishFontName: FengYuSettingsSnapshot.normalizedFontName(
                defaults.string(forKey: Key.englishFontName)
                    ?? FengYuSettingsSnapshot.defaults.englishFontName
            ),
            syncDirectoryPath: FengYuSettingsSnapshot.normalizedSyncDirectoryPath(
                defaults.string(forKey: Key.syncDirectoryPath)
                    ?? FengYuSettingsSnapshot.defaults.syncDirectoryPath
            )
        )
    }

    private func write(_ snapshot: FengYuSettingsSnapshot) {
        defaults.set(snapshot.schema.rawValue, forKey: Key.schema)
        defaults.set(snapshot.usesFullWidth, forKey: Key.fullWidth)
        defaults.set(snapshot.usesASCIIPunctuation, forKey: Key.asciiPunctuation)
        defaults.set(snapshot.autoPairPunctuation, forKey: Key.autoPairPunctuation)
        defaults.set(
            snapshot.punctuationConversions.map(\.rawValue).sorted(),
            forKey: Key.punctuationConversions
        )
        defaults.set(snapshot.usesSimplifiedChinese, forKey: Key.simplified)
        defaults.set(snapshot.rememberAppInputMode, forKey: Key.rememberAppInputMode)
        defaults.set(snapshot.contextRecommendationEnabled, forKey: Key.contextRecommendationEnabled)
        defaults.set(snapshot.contextSentenceCompositionEnabled, forKey: Key.contextSentenceCompositionEnabled)
        defaults.set(snapshot.contextNextWordPredictionEnabled, forKey: Key.contextNextWordPredictionEnabled)
        defaults.set(snapshot.showEnglishGloss, forKey: Key.showEnglishGloss)
        defaults.set(snapshot.showPhonetic, forKey: Key.showPhonetic)
        defaults.set(snapshot.candidateTranslationEnabled, forKey: Key.candidateTranslationEnabled)
        defaults.set(snapshot.translationTargetLanguage.rawValue, forKey: Key.translationTargetLanguage)
        defaults.set(snapshot.onlineTranslationProvider.rawValue, forKey: Key.onlineTranslationProvider)
        defaults.set(
            FengYuSettingsSnapshot.normalizedTranslationEndpoint(snapshot.onlineTranslationEndpoint),
            forKey: Key.onlineTranslationEndpoint
        )
        defaults.set(
            FengYuSettingsSnapshot.normalizedTranslationEndpoint(snapshot.deepLTranslationEndpoint),
            forKey: Key.deepLTranslationEndpoint
        )
        defaults.set(
            FengYuSettingsSnapshot.normalizedTranslationModel(snapshot.onlineTranslationModel),
            forKey: Key.onlineTranslationModel
        )
        defaults.set(snapshot.preferOnlineTranslation, forKey: Key.preferOnlineTranslation)
        defaults.set(snapshot.candidateOrientation.rawValue, forKey: Key.orientation)
        defaults.set(snapshot.colorScheme.rawValue, forKey: Key.colorScheme)
        defaults.set(snapshot.candidateLayoutDensity.rawValue, forKey: Key.layoutDensity)
        defaults.set(
            FengYuSettingsSnapshot.clampedCornerRadius(snapshot.candidateCornerRadius),
            forKey: Key.cornerRadius
        )
        defaults.set(
            FengYuSettingsSnapshot.clampedPadding(snapshot.candidatePadding),
            forKey: Key.padding
        )
        defaults.set(
            FengYuSettingsSnapshot.normalizedFontName(snapshot.chineseFontName),
            forKey: Key.chineseFontName
        )
        defaults.set(
            FengYuSettingsSnapshot.normalizedFontName(snapshot.englishFontName),
            forKey: Key.englishFontName
        )
        let normalizedSync = FengYuSettingsSnapshot.normalizedSyncDirectoryPath(
            snapshot.syncDirectoryPath
        )
        if normalizedSync.isEmpty {
            defaults.removeObject(forKey: Key.syncDirectoryPath)
        } else {
            defaults.set(normalizedSync, forKey: Key.syncDirectoryPath)
        }
    }

    private func intValue(forKey key: String) -> Int? {
        guard let raw = defaults.object(forKey: key) else {
            return nil
        }
        if let number = raw as? NSNumber {
            // Avoid treating booleans as integers if preferences are corrupted.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            return number.intValue
        }
        if let string = raw as? String {
            return Int(string)
        }
        return nil
    }

    private func enumValue<Value: RawRepresentable>(
        _ type: Value.Type,
        forKey key: String
    ) -> Value?
    where Value.RawValue == String {
        defaults.string(forKey: key).flatMap(Value.init(rawValue:))
    }

    private func punctuationConversions() -> Set<PunctuationConversion> {
        guard let values = defaults.stringArray(forKey: Key.punctuationConversions) else {
            return PunctuationConversion.defaults
        }
        return Set(values.compactMap(PunctuationConversion.init(rawValue:)))
    }

    private func boolValue(forKey key: String) -> Bool? {
        guard defaults.object(forKey: key) != nil else {
            return nil
        }
        return defaults.bool(forKey: key)
    }
}

enum UserDataMigrator {
    static func migrate(from sourceDir: URL, to targetDir: URL) throws {
        let source = sourceDir.standardizedFileURL
        let target = targetDir.standardizedFileURL
        guard source != target else { return }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: source.path) else { return }
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)

        if let items = try? fileManager.contentsOfDirectory(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in items {
                let name = item.lastPathComponent
                let isFrequency = name == "user_frequency.tsv"
                    || (name.hasPrefix("user_frequency.") && name.hasSuffix(".tsv"))
                let isRules = name == "app_rules.tsv"
                guard isFrequency || isRules else { continue }
                let dest = target.appendingPathComponent(name)
                if !fileManager.fileExists(atPath: dest.path) {
                    try fileManager.copyItem(at: item, to: dest)
                }
            }
        }

        let sourceCustom = source.appendingPathComponent("custom_words.tsv")
        let targetCustom = target.appendingPathComponent("custom_words.tsv")
        if fileManager.fileExists(atPath: sourceCustom.path) {
            if !fileManager.fileExists(atPath: targetCustom.path) {
                try fileManager.copyItem(at: sourceCustom, to: targetCustom)
            } else {
                let tempConflict = target.appendingPathComponent("custom_words-local-migration.tsv")
                if fileManager.fileExists(atPath: tempConflict.path) {
                    try fileManager.removeItem(at: tempConflict)
                }
                try fileManager.copyItem(at: sourceCustom, to: tempConflict)
                _ = try CustomWordsStore(fileURL: targetCustom).load()
            }
        }
    }
}

private extension NSLock {
    func fengYuWithLock<Result>(_ operation: () -> Result) -> Result {
        lock()
        defer { unlock() }
        return operation()
    }
}

import AppKit
import Foundation

enum AppInputMode: String, CaseIterable, Equatable, Sendable {
    case chinese
    case english

    init(isASCIIMode: Bool) {
        self = isASCIIMode ? .english : .chinese
    }

    var isASCIIMode: Bool {
        self == .english
    }

    var displayName: String {
        switch self {
        case .chinese: "中文"
        case .english: "英文"
        }
    }
}

enum AppInputModeRuleAction: String, CaseIterable, Equatable, Sendable {
    case chinese
    case english
    case none

    var mode: AppInputMode? {
        switch self {
        case .chinese: .chinese
        case .english: .english
        case .none: nil
        }
    }

    var displayName: String {
        switch self {
        case .chinese: "中文"
        case .english: "英文"
        case .none: "不干预"
        }
    }
}

enum AppInputModeRuleSource: Equatable, Sendable {
    case builtIn
    case user
    case overridden

    var displayName: String {
        switch self {
        case .builtIn: "内置"
        case .user: "自定义"
        case .overridden: "已覆盖"
        }
    }
}

struct BuiltInAppInputModeRule: Equatable, Sendable {
    let bundleIdentifier: String
    let displayName: String
    let mode: AppInputMode
}

struct AppInputModeRuleOverride: Equatable, Sendable {
    var bundleIdentifier: String
    var action: AppInputModeRuleAction
    var displayName: String?
}

struct AppInputModeEffectiveRule: Identifiable, Equatable, Sendable {
    var id: String { AppInputModeRulesStore.normalizeBundleIdentifier(bundleIdentifier) }
    var bundleIdentifier: String
    var displayName: String
    var mode: AppInputMode
    var source: AppInputModeRuleSource
}

enum AppInputModeRulesStoreError: LocalizedError {
    case invalidLine(Int)
    case emptyBundleIdentifier(Int)
    case invalidBundleIdentifier(Int)
    case invalidMode(Int)
    case duplicateBundleIdentifier(Int, Int)

    var errorDescription: String? {
        switch self {
        case let .invalidLine(line):
            "应用规则文件第 \(line) 行格式不正确。每行应为“Bundle ID、模式、可选应用名称”。"
        case let .emptyBundleIdentifier(index):
            "第 \(index) 条应用规则的 Bundle ID 不能为空。"
        case let .invalidBundleIdentifier(index):
            "第 \(index) 条应用规则的 Bundle ID 包含制表符、空白或换行符。"
        case let .invalidMode(index):
            "第 \(index) 条应用规则的模式无效，仅支持 chinese、english 或 none。"
        case let .duplicateBundleIdentifier(index, firstIndex):
            "第 \(index) 条应用规则与第 \(firstIndex) 条规则的 Bundle ID 重复。"
        }
    }
}

extension Notification.Name {
    static let fengYuAppRulesDidChange = Notification.Name("FengYuAppRulesDidChange")
}

struct AppInputModeRulesStore: Sendable {
    static let header = "# BundleID<Tab>模式(chinese|english|none)<Tab>可选应用名称"

    static let builtInRules: [BuiltInAppInputModeRule] = [
        // Code editors & terminals default to English/ASCII half-width
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.microsoft.VSCode",
            displayName: "Visual Studio Code",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.microsoft.VSCodeInsiders",
            displayName: "VS Code Insiders",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.todesktop.230313mzl4w4u92",
            displayName: "Cursor",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.apple.dt.Xcode",
            displayName: "Xcode",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.apple.Terminal",
            displayName: "终端",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.googlecode.iterm2",
            displayName: "iTerm2",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "dev.warp.Warp-Stable",
            displayName: "Warp",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.mitchellh.ghostty",
            displayName: "Ghostty",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "org.alacritty",
            displayName: "Alacritty",
            mode: .english
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "net.kovidgoyal.kitty",
            displayName: "Kitty",
            mode: .english
        ),
        // Chat & note-taking apps default to Chinese
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.tencent.xinWeChat",
            displayName: "微信",
            mode: .chinese
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.electron.lark",
            displayName: "飞书",
            mode: .chinese
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.bytedance.lark",
            displayName: "飞书",
            mode: .chinese
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.alibaba.DingTalkMac",
            displayName: "钉钉",
            mode: .chinese
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.tencent.qq",
            displayName: "QQ",
            mode: .chinese
        ),
        BuiltInAppInputModeRule(
            bundleIdentifier: "com.apple.Notes",
            displayName: "备忘录",
            mode: .chinese
        ),
    ]

    static let builtInByNormalizedID: [String: BuiltInAppInputModeRule] = {
        var map = [String: BuiltInAppInputModeRule]()
        for rule in builtInRules {
            map[normalizeBundleIdentifier(rule.bundleIdentifier)] = rule
        }
        return map
    }()

    let fileURL: URL

    static func applicationDefaults() throws -> Self {
        let paths = try InputServicePaths.applicationDefaults()
        return Self(fileURL: paths.userData.appendingPathComponent("app_rules.tsv"))
    }

    static func normalizeBundleIdentifier(_ bundleIdentifier: String) -> String {
        bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func loadOverrides() throws -> [AppInputModeRuleOverride] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }

        var contents = try String(contentsOf: fileURL, encoding: .utf8)
        if contents.hasPrefix("\u{FEFF}") {
            contents.removeFirst()
        }

        var overrides = [AppInputModeRuleOverride]()
        for (offset, rawLine) in contents.components(separatedBy: .newlines).enumerated() {
            let lineNumber = offset + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
                continue
            }
            let fields = rawLine.components(separatedBy: "\t")
            guard fields.count == 2 || fields.count == 3 else {
                throw AppInputModeRulesStoreError.invalidLine(lineNumber)
            }
            let rawBundle = fields[0].trimmingCharacters(in: .whitespaces)
            let rawAction = fields[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard let action = AppInputModeRuleAction(rawValue: rawAction) else {
                throw AppInputModeRulesStoreError.invalidMode(lineNumber)
            }
            let displayName: String?
            if fields.count == 3 {
                let name = fields[2].trimmingCharacters(in: .whitespaces)
                displayName = name.isEmpty ? nil : name
            } else {
                displayName = nil
            }
            overrides.append(
                AppInputModeRuleOverride(
                    bundleIdentifier: rawBundle,
                    action: action,
                    displayName: displayName
                )
            )
        }
        return try Self.validated(overrides)
    }

    /// Lenient loader for runtime activation: skips corrupted lines so a malformed
    /// file can never disrupt text input.
    func loadOverridesLenient() -> [AppInputModeRuleOverride] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
            var contents = try? String(contentsOf: fileURL, encoding: .utf8)
        else {
            return []
        }
        if contents.hasPrefix("\u{FEFF}") {
            contents.removeFirst()
        }
        var seen = Set<String>()
        var overrides = [AppInputModeRuleOverride]()
        for rawLine in contents.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
                continue
            }
            let fields = rawLine.components(separatedBy: "\t")
            guard fields.count == 2 || fields.count == 3 else {
                continue
            }
            let bundle = fields[0].trimmingCharacters(in: .whitespaces)
            let normalized = Self.normalizeBundleIdentifier(bundle)
            guard !normalized.isEmpty,
                !bundle.contains(where: \.isWhitespace),
                !seen.contains(normalized),
                let action = AppInputModeRuleAction(
                    rawValue: fields[1].trimmingCharacters(in: .whitespaces).lowercased()
                )
            else {
                continue
            }
            seen.insert(normalized)
            let displayName: String? = fields.count == 3
                ? {
                    let value = fields[2].trimmingCharacters(in: .whitespaces)
                    return value.isEmpty ? nil : value
                }()
                : nil
            overrides.append(
                AppInputModeRuleOverride(
                    bundleIdentifier: bundle,
                    action: action,
                    displayName: displayName
                )
            )
        }
        return overrides
    }

    @discardableResult
    func saveOverrides(_ overrides: [AppInputModeRuleOverride]) throws -> [AppInputModeRuleOverride] {
        let normalized = try Self.validated(overrides)
        var lines = [Self.header]
        for entry in normalized {
            var fields = [entry.bundleIdentifier, entry.action.rawValue]
            if let displayName = entry.displayName, !displayName.isEmpty {
                fields.append(displayName)
            }
            lines.append(fields.joined(separator: "\t"))
        }
        let contents = lines.joined(separator: "\n") + "\n"
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: fileURL, atomically: true, encoding: .utf8)
        return normalized
    }

    func removeOverridesFile() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: fileURL)
    }

    static func effectiveRules(from overrides: [AppInputModeRuleOverride]) -> [AppInputModeEffectiveRule] {
        var overrideMap = [String: AppInputModeRuleOverride]()
        var overrideOrder = [String]()
        for item in overrides {
            let key = normalizeBundleIdentifier(item.bundleIdentifier)
            overrideMap[key] = item
            overrideOrder.append(key)
        }

        var result = [AppInputModeEffectiveRule]()
        var handled = Set<String>()

        for builtIn in builtInRules {
            let key = normalizeBundleIdentifier(builtIn.bundleIdentifier)
            handled.insert(key)
            if let override = overrideMap[key] {
                guard let mode = override.action.mode else {
                    continue
                }
                result.append(
                    AppInputModeEffectiveRule(
                        bundleIdentifier: builtIn.bundleIdentifier,
                        displayName: override.displayName ?? builtIn.displayName,
                        mode: mode,
                        source: mode == builtIn.mode ? .builtIn : .overridden
                    )
                )
            } else {
                result.append(
                    AppInputModeEffectiveRule(
                        bundleIdentifier: builtIn.bundleIdentifier,
                        displayName: builtIn.displayName,
                        mode: builtIn.mode,
                        source: .builtIn
                    )
                )
            }
        }

        for key in overrideOrder where !handled.contains(key) {
            guard let override = overrideMap[key], let mode = override.action.mode else {
                continue
            }
            result.append(
                AppInputModeEffectiveRule(
                    bundleIdentifier: override.bundleIdentifier,
                    displayName: override.displayName ?? resolvedAppDisplayName(for: override.bundleIdentifier),
                    mode: mode,
                    source: .user
                )
            )
        }

        return result
    }

    static func overrides(forEffectiveRules desiredRules: [AppInputModeEffectiveRule]) throws -> [AppInputModeRuleOverride] {
        var desiredByKey = [String: AppInputModeEffectiveRule]()
        var orderedKeys = [String]()
        for (offset, rule) in desiredRules.enumerated() {
            let index = offset + 1
            let bundle = rule.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundle.isEmpty else {
                throw AppInputModeRulesStoreError.emptyBundleIdentifier(index)
            }
            guard !bundle.contains(where: \.isWhitespace) else {
                throw AppInputModeRulesStoreError.invalidBundleIdentifier(index)
            }
            let key = normalizeBundleIdentifier(bundle)
            if let existingOffset = orderedKeys.firstIndex(of: key) {
                throw AppInputModeRulesStoreError.duplicateBundleIdentifier(index, existingOffset + 1)
            }
            orderedKeys.append(key)
            desiredByKey[key] = AppInputModeEffectiveRule(
                bundleIdentifier: bundle,
                displayName: rule.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                mode: rule.mode,
                source: rule.source
            )
        }

        var overrides = [AppInputModeRuleOverride]()
        for builtIn in builtInRules {
            let key = normalizeBundleIdentifier(builtIn.bundleIdentifier)
            if let desired = desiredByKey[key] {
                if desired.mode != builtIn.mode {
                    overrides.append(
                        AppInputModeRuleOverride(
                            bundleIdentifier: builtIn.bundleIdentifier,
                            action: desired.mode == .chinese ? .chinese : .english,
                            displayName: desired.displayName.isEmpty ? builtIn.displayName : desired.displayName
                        )
                    )
                }
            } else {
                overrides.append(
                    AppInputModeRuleOverride(
                        bundleIdentifier: builtIn.bundleIdentifier,
                        action: .none,
                        displayName: builtIn.displayName
                    )
                )
            }
        }

        for key in orderedKeys where builtInByNormalizedID[key] == nil {
            guard let desired = desiredByKey[key] else { continue }
            let cleanName = desired.displayName.replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            overrides.append(
                AppInputModeRuleOverride(
                    bundleIdentifier: desired.bundleIdentifier,
                    action: desired.mode == .chinese ? .chinese : .english,
                    displayName: cleanName.isEmpty ? nil : cleanName
                )
            )
        }

        return overrides
    }

    static func resolvedAppDisplayName(for bundleIdentifier: String) -> String {
        let key = normalizeBundleIdentifier(bundleIdentifier)
        if let builtIn = builtInByNormalizedID[key] {
            return builtIn.displayName
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
            let bundle = Bundle(url: appURL)
        {
            if let localized = bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String,
                !localized.isEmpty
            {
                return localized
            }
            if let localizedName = bundle.localizedInfoDictionary?["CFBundleName"] as? String,
                !localizedName.isEmpty
            {
                return localizedName
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                !name.isEmpty
            {
                return name
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
                !name.isEmpty
            {
                return name
            }
        }
        return bundleIdentifier
    }

    private static func validated(
        _ overrides: [AppInputModeRuleOverride]
    ) throws -> [AppInputModeRuleOverride] {
        var firstIndexByKey = [String: Int]()
        return try overrides.enumerated().map { offset, entry in
            let index = offset + 1
            let bundle = entry.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundle.isEmpty else {
                throw AppInputModeRulesStoreError.emptyBundleIdentifier(index)
            }
            guard !bundle.contains(where: \.isWhitespace) else {
                throw AppInputModeRulesStoreError.invalidBundleIdentifier(index)
            }
            let key = normalizeBundleIdentifier(bundle)
            if let firstIndex = firstIndexByKey[key] {
                throw AppInputModeRulesStoreError.duplicateBundleIdentifier(index, firstIndex)
            }
            firstIndexByKey[key] = index
            let cleanedName = entry.displayName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            return AppInputModeRuleOverride(
                bundleIdentifier: bundle,
                action: entry.action,
                displayName: (cleanedName?.isEmpty == false) ? cleanedName : nil
            )
        }
    }
}

struct AppModeActivationDecision: Equatable, Sendable {
    let targetASCIIMode: Bool
    let shouldUpdateSession: Bool
    let indicatorState: InputModeIndicatorState?
}

final class AppInputModeCoordinator: @unchecked Sendable {
    static let shared: AppInputModeCoordinator = {
        let store = try? AppInputModeRulesStore.applicationDefaults()
        return AppInputModeCoordinator(store: store)
    }()

    private struct FileFingerprint: Equatable {
        let modificationDate: Date?
        let fileSize: UInt64
    }

    private let lock = NSLock()
    private var store: AppInputModeRulesStore?
    private var cachedOverrides = [String: AppInputModeRuleOverride]()
    private var orderedOverrides = [AppInputModeRuleOverride]()
    private var lastFingerprint: FileFingerprint?
    private var hasLoadedFile = false
    private var rememberedModeByBundleID = [String: AppInputMode]()
    private var lastGlobalMode: AppInputMode?
    private var currentActiveBundleIdentifier: String?

    init(store: AppInputModeRulesStore?) {
        self.store = store
    }

    var activeAppBundleIdentifier: String? {
        lock.lock()
        defer { lock.unlock() }
        return currentActiveBundleIdentifier
    }

    var activeAppDisplayName: String? {
        guard let bundleID = activeAppBundleIdentifier else {
            return nil
        }
        return AppInputModeRulesStore.resolvedAppDisplayName(for: bundleID)
    }

    func effectiveRule(for bundleIdentifier: String) -> AppInputMode? {
        lock.lock()
        defer { lock.unlock() }
        reloadOverridesIfNeededLocked()
        return effectiveRuleLocked(for: bundleIdentifier)
    }

    func allEffectiveRules() -> [AppInputModeEffectiveRule] {
        lock.lock()
        defer { lock.unlock() }
        reloadOverridesIfNeededLocked()
        return AppInputModeRulesStore.effectiveRules(from: orderedOverrides)
    }

    func rememberedMode(for bundleIdentifier: String) -> AppInputMode? {
        let key = AppInputModeRulesStore.normalizeBundleIdentifier(bundleIdentifier)
        lock.lock()
        defer { lock.unlock() }
        return rememberedModeByBundleID[key]
    }

    func resolveActivation(
        bundleIdentifier: String?,
        currentSessionASCIIMode: Bool,
        rememberLastMode: Bool
    ) -> AppModeActivationDecision {
        lock.lock()
        defer { lock.unlock() }

        let currentMode = AppInputMode(isASCIIMode: currentSessionASCIIMode)
        guard let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else {
            lastGlobalMode = currentMode
            return AppModeActivationDecision(
                targetASCIIMode: currentMode.isASCIIMode,
                shouldUpdateSession: false,
                indicatorState: nil
            )
        }

        currentActiveBundleIdentifier = trimmed
        reloadOverridesIfNeededLocked()

        let key = AppInputModeRulesStore.normalizeBundleIdentifier(trimmed)
        let targetMode: AppInputMode?
        if rememberLastMode {
            targetMode = rememberedModeByBundleID[key] ?? effectiveRuleLocked(for: trimmed)
        } else {
            targetMode = effectiveRuleLocked(for: trimmed)
        }

        let finalMode = targetMode ?? currentMode
        if rememberLastMode {
            rememberedModeByBundleID[key] = finalMode
        }

        let shouldUpdateSession = finalMode != currentMode
        let previousGlobal = lastGlobalMode
        lastGlobalMode = finalMode

        let indicatorState: InputModeIndicatorState?
        if shouldUpdateSession || (previousGlobal != nil && previousGlobal != finalMode) {
            indicatorState = InputModeIndicatorState(isASCIIMode: finalMode.isASCIIMode)
        } else {
            indicatorState = nil
        }

        return AppModeActivationDecision(
            targetASCIIMode: finalMode.isASCIIMode,
            shouldUpdateSession: shouldUpdateSession,
            indicatorState: indicatorState
        )
    }

    func recordModeChange(
        bundleIdentifier: String?,
        isASCIIMode: Bool,
        rememberLastMode: Bool
    ) {
        let mode = AppInputMode(isASCIIMode: isASCIIMode)
        lock.lock()
        lastGlobalMode = mode
        if rememberLastMode,
            let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        {
            let key = AppInputModeRulesStore.normalizeBundleIdentifier(trimmed)
            rememberedModeByBundleID[key] = mode
        }
        lock.unlock()
    }

    func setRule(
        _ action: AppInputModeRuleAction,
        for bundleIdentifier: String,
        displayName: String? = nil
    ) throws {
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = AppInputModeRulesStore.normalizeBundleIdentifier(trimmed)
        guard !key.isEmpty else {
            throw AppInputModeRulesStoreError.emptyBundleIdentifier(1)
        }

        try lock.withLocked {
            reloadOverridesIfNeededLocked()
            var next = orderedOverrides.filter {
                AppInputModeRulesStore.normalizeBundleIdentifier($0.bundleIdentifier) != key
            }
            let builtIn = AppInputModeRulesStore.builtInByNormalizedID[key]
            switch action {
            case .none:
                if let builtIn {
                    next.append(
                        AppInputModeRuleOverride(
                            bundleIdentifier: builtIn.bundleIdentifier,
                            action: .none,
                            displayName: builtIn.displayName
                        )
                    )
                }
                rememberedModeByBundleID.removeValue(forKey: key)
            case .chinese, .english:
                let desiredMode = action == .chinese ? AppInputMode.chinese : .english
                if builtIn == nil || builtIn?.mode != desiredMode {
                    next.append(
                        AppInputModeRuleOverride(
                            bundleIdentifier: builtIn?.bundleIdentifier ?? trimmed,
                            action: action,
                            displayName: displayName ?? builtIn?.displayName
                        )
                    )
                }
                rememberedModeByBundleID[key] = desiredMode
            }
            if let store {
                let saved = try store.saveOverrides(next)
                applyOverridesLocked(saved)
                lastFingerprint = currentFileFingerprintLocked()
                hasLoadedFile = true
            } else {
                applyOverridesLocked(next)
            }
        }
        NotificationCenter.default.post(name: .fengYuAppRulesDidChange, object: self)
    }

    func saveEffectiveRules(_ rules: [AppInputModeEffectiveRule]) throws {
        let overrides = try AppInputModeRulesStore.overrides(forEffectiveRules: rules)
        try lock.withLocked {
            if let store {
                let saved = try store.saveOverrides(overrides)
                applyOverridesLocked(saved)
                lastFingerprint = currentFileFingerprintLocked()
                hasLoadedFile = true
            } else {
                applyOverridesLocked(overrides)
            }
            // Refresh memory for apps whose rules changed explicitly.
            for rule in rules {
                let key = AppInputModeRulesStore.normalizeBundleIdentifier(rule.bundleIdentifier)
                if rememberedModeByBundleID[key] != nil {
                    rememberedModeByBundleID[key] = rule.mode
                }
            }
        }
        NotificationCenter.default.post(name: .fengYuAppRulesDidChange, object: self)
    }

    func resetUserRules() throws {
        try lock.withLocked {
            try store?.removeOverridesFile()
            applyOverridesLocked([])
            lastFingerprint = currentFileFingerprintLocked()
            hasLoadedFile = true
            rememberedModeByBundleID.removeAll()
        }
        NotificationCenter.default.post(name: .fengYuAppRulesDidChange, object: self)
    }

    func clearMemory() {
        lock.lock()
        rememberedModeByBundleID.removeAll()
        lastGlobalMode = nil
        lock.unlock()
    }

    func reloadFromDisk() {
        lock.lock()
        hasLoadedFile = false
        reloadOverridesIfNeededLocked()
        lock.unlock()
    }

    func refreshStoreFromApplicationDefaults() {
        lock.lock()
        store = try? AppInputModeRulesStore.applicationDefaults()
        hasLoadedFile = false
        lastFingerprint = nil
        reloadOverridesIfNeededLocked()
        lock.unlock()
    }

    private func effectiveRuleLocked(for bundleIdentifier: String) -> AppInputMode? {
        let key = AppInputModeRulesStore.normalizeBundleIdentifier(bundleIdentifier)
        if let override = cachedOverrides[key] {
            return override.action.mode
        }
        return AppInputModeRulesStore.builtInByNormalizedID[key]?.mode
    }

    private func reloadOverridesIfNeededLocked() {
        guard let store else {
            return
        }
        let fingerprint = currentFileFingerprintLocked()
        if hasLoadedFile, fingerprint == lastFingerprint {
            return
        }
        let loaded = store.loadOverridesLenient()
        applyOverridesLocked(loaded)
        lastFingerprint = fingerprint
        hasLoadedFile = true
    }

    private func applyOverridesLocked(_ overrides: [AppInputModeRuleOverride]) {
        orderedOverrides = overrides
        var map = [String: AppInputModeRuleOverride]()
        for item in overrides {
            map[AppInputModeRulesStore.normalizeBundleIdentifier(item.bundleIdentifier)] = item
        }
        cachedOverrides = map
    }

    private func currentFileFingerprintLocked() -> FileFingerprint? {
        guard let fileURL = store?.fileURL,
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        else {
            return nil
        }
        let date = attrs[.modificationDate] as? Date
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return FileFingerprint(modificationDate: date, fileSize: size)
    }
}

private extension NSLock {
    func withLocked<Result>(_ operation: () throws -> Result) rethrows -> Result {
        lock()
        defer { unlock() }
        return try operation()
    }
}

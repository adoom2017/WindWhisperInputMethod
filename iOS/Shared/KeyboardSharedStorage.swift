import Foundation

enum KeyboardSharedPreferences {
    static let appGroupIdentifier = "group.com.shendongchun.windwhisper"
    static let schemaKey = "schema"
    static let hapticIntensityKey = "hapticIntensity"
    static let defaultHapticIntensity = 0.9
    static let keySoundEnabledKey = "keySoundEnabled"
    static let defaultKeySoundEnabled = true
    /// Show the uncommitted code in the host text field (like the system
    /// keyboards) instead of above the keys.
    static let inlineCompositionKey = "inlineComposition"
    static let defaultInlineComposition = true
    /// Suggest likely next words after a commit instead of punctuation.
    static let inputPredictionKey = "inputPrediction"
    static let defaultInputPrediction = true
    /// Show Xiaohe double-pinyin initial/final corner hints on letter keys.
    static let showDoublePinyinHintsKey = "showDoublePinyinHints"
    static let defaultShowDoublePinyinHints = true
    /// Show an ephemeral privacy-first quick-paste capsule when new clipboard text is detected.
    static let clipboardCapsuleEnabledKey = "clipboardCapsuleEnabled"
    static let defaultClipboardCapsuleEnabled = true
    /// Automatically complete paired punctuation (e.g. （） 【】 《》 “” ‘’) and move the caret inside.
    static let autoPairPunctuationKey = "autoPairPunctuation"
    static let defaultAutoPairPunctuation = false
    static let deviceIdKey = "WindWhisperDeviceId"
    static let userFrequencyDidSyncNotification = "com.shendongchun.windwhisper.userFrequencyDidSync"
    static let syncFolderBookmarkKey = "syncFolderBookmark"
    static let syncFolderNameKey = "syncFolderName"
    static let lastSyncTimestampKey = "lastSyncTimestamp"

    static func normalizedHapticIntensity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultHapticIntensity }
        return min(max(value, 0), 1)
    }

    static func keySoundEnabled(in defaults: UserDefaults?) -> Bool {
        guard let defaults, defaults.object(forKey: keySoundEnabledKey) != nil else {
            return defaultKeySoundEnabled
        }
        return defaults.bool(forKey: keySoundEnabledKey)
    }
}

/// Native iOS keyboard system sound IDs (`AudioToolbox` `SystemSoundID`),
/// matching the built-in iOS/iPadOS keyboard's three acoustic categories.
enum KeyboardKeySound: UInt32, Equatable, Sendable {
    /// Standard character, punctuation, spacebar, and candidate click (`key_press_click.caf`).
    case input = 1123
    /// Backspace / delete click (`key_press_delete.caf`).
    case delete = 1155
    /// Modifier & control key click: Shift, 123/ABC, #+=, Return, 中/英, Globe, Dismiss (`key_press_modifier.caf`).
    case modifier = 1156
}

enum KeyboardSharedStorage {
    static func sharedContainerURL() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: KeyboardSharedPreferences.appGroupIdentifier
        ) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSLocalizedDescriptionKey: "无法读取宿主 App 的共享输入数据。"
            ])
        }
        return container
    }

    static func userDataURL() throws -> URL {
        try sharedContainerURL().appendingPathComponent("User", isDirectory: true)
    }

    static func deviceId() -> String {
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        if let existing = defaults.string(forKey: KeyboardSharedPreferences.deviceIdKey), !existing.isEmpty {
            return existing
        }
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        let generated = "ios-\(hex)"
        defaults.set(generated, forKey: KeyboardSharedPreferences.deviceIdKey)
        return generated
    }

    static func postUserFrequencyDidSync() {
        let name = CFNotificationName(KeyboardSharedPreferences.userFrequencyDidSyncNotification as CFString)
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            name,
            nil,
            nil,
            true
        )
    }

    static func saveSyncFolder(url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        defaults.set(bookmark, forKey: KeyboardSharedPreferences.syncFolderBookmarkKey)
        defaults.set(url.lastPathComponent, forKey: KeyboardSharedPreferences.syncFolderNameKey)
    }

    static func clearSyncFolder() {
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        defaults.removeObject(forKey: KeyboardSharedPreferences.syncFolderBookmarkKey)
        defaults.removeObject(forKey: KeyboardSharedPreferences.syncFolderNameKey)
        defaults.removeObject(forKey: KeyboardSharedPreferences.lastSyncTimestampKey)
    }

    static func syncFolderName() -> String? {
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        return defaults.string(forKey: KeyboardSharedPreferences.syncFolderNameKey)
    }

    static func lastSyncDate() -> Date? {
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        let ts = defaults.double(forKey: KeyboardSharedPreferences.lastSyncTimestampKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static func resolveSyncFolderURL() -> URL? {
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        guard let bookmark = defaults.data(forKey: KeyboardSharedPreferences.syncFolderBookmarkKey) else {
            return nil
        }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        if isStale {
            try? saveSyncFolder(url: url)
        }
        return url
    }

    @discardableResult
    static func synchronizeConfiguredFolder() throws -> UserDataFolderSynchronizer.SyncReport? {
        guard let remoteURL = resolveSyncFolderURL() else { return nil }
        let accessed = remoteURL.startAccessingSecurityScopedResource()
        defer { if accessed { remoteURL.stopAccessingSecurityScopedResource() } }

        let localUserData = try userDataURL()
        let fileManager = FileManager.default
        if let remoteItems = try? fileManager.contentsOfDirectory(
            at: remoteURL,
            includingPropertiesForKeys: [.isUbiquitousItemKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in remoteItems where item.pathExtension == "tsv" {
                try? fileManager.startDownloadingUbiquitousItem(at: item)
            }
        }

        let report = try UserDataFolderSynchronizer.synchronize(
            localUserData: localUserData,
            remoteFolder: remoteURL,
            localDeviceId: deviceId()
        )
        let defaults = UserDefaults(suiteName: KeyboardSharedPreferences.appGroupIdentifier) ?? .standard
        defaults.set(report.timestamp.timeIntervalSince1970, forKey: KeyboardSharedPreferences.lastSyncTimestampKey)
        postUserFrequencyDidSync()
        return report
    }
}

// MARK: - Spacebar Cursor Trackpad State Machine

/// Pure touch-coordinate state machine for spacebar horizontal cursor dragging.
/// Only activates when `canActivate` is true (i.e. not actively composing) so
/// normal space taps and marked-text commits are never disrupted.
struct SpacebarTrackpadStateMachine: Sendable {
    enum State: Equatable, Sendable {
        case idle
        case disabled
        case tracking
        case active
    }

    struct Update: Equatable, Sendable {
        let didActivate: Bool
        let characterSteps: Int
    }

    let activationThreshold: Double
    let stepDistance: Double

    private(set) var state: State = .idle
    private var startX: Double = 0
    private var startY: Double = 0
    private var lastX: Double = 0
    private var accumulatedDelta: Double = 0

    init(activationThreshold: Double = 14, stepDistance: Double = 11) {
        self.activationThreshold = max(1, activationThreshold)
        self.stepDistance = max(1, stepDistance)
    }

    var isActive: Bool { state == .active }
    var didActivateInCurrentTouch: Bool { state == .active }

    mutating func begin(x: Double, y: Double, canActivate: Bool) {
        startX = x
        startY = y
        lastX = x
        accumulatedDelta = 0
        state = canActivate ? .tracking : .disabled
    }

    mutating func move(x: Double, y: Double) -> Update {
        switch state {
        case .idle, .disabled:
            return Update(didActivate: false, characterSteps: 0)
        case .tracking:
            let dx = x - startX
            let dy = y - startY
            let absX = abs(dx)
            let absY = abs(dy)
            if absY >= activationThreshold && absY > absX {
                state = .disabled
                return Update(didActivate: false, characterSteps: 0)
            }
            guard absX >= activationThreshold && absX >= absY else {
                lastX = x
                return Update(didActivate: false, characterSteps: 0)
            }
            state = .active
            lastX = x
            let direction = dx > 0 ? 1 : -1
            let excess = absX - activationThreshold
            let extraSteps = Int(excess / stepDistance)
            let remainder = excess - Double(extraSteps) * stepDistance
            accumulatedDelta = Double(direction) * remainder
            return Update(didActivate: true, characterSteps: direction * (1 + extraSteps))
        case .active:
            let delta = x - lastX
            lastX = x
            accumulatedDelta += delta
            var steps = 0
            while accumulatedDelta >= stepDistance {
                steps += 1
                accumulatedDelta -= stepDistance
            }
            while accumulatedDelta <= -stepDistance {
                steps -= 1
                accumulatedDelta += stepDistance
            }
            return Update(didActivate: false, characterSteps: steps)
        }
    }

    /// Ends the touch and returns `true` when cursor trackpad activated and
    /// should suppress the normal spacebar tap action.
    mutating func end() -> Bool {
        let consumed = state == .active
        reset()
        return consumed
    }

    mutating func cancel() {
        reset()
    }

    private mutating func reset() {
        state = .idle
        startX = 0
        startY = 0
        lastX = 0
        accumulatedDelta = 0
    }
}

// MARK: - Backspace Swipe-Left Clear Composing State Machine

/// Pure touch-coordinate state machine for clearing the active composing buffer
/// with a leftward swipe starting on the backspace key.
struct BackspaceSwipeStateMachine: Sendable {
    enum Action: Equatable, Sendable {
        case none
        case clearComposing
    }

    let swipeLeftThreshold: Double

    private var isTracking = false
    private var startX: Double = 0
    private var startY: Double = 0
    private(set) var didTriggerSwipeClear = false

    init(swipeLeftThreshold: Double = 24) {
        self.swipeLeftThreshold = max(1, swipeLeftThreshold)
    }

    mutating func begin(x: Double, y: Double, isComposing: Bool) {
        _ = isComposing
        isTracking = true
        startX = x
        startY = y
        didTriggerSwipeClear = false
    }

    mutating func move(x: Double, y: Double, isComposing: Bool) -> Action {
        guard isTracking, !didTriggerSwipeClear else { return .none }
        let dx = x - startX
        let dy = y - startY
        guard dx <= -swipeLeftThreshold, abs(dx) > abs(dy) else { return .none }
        guard isComposing else { return .none }
        didTriggerSwipeClear = true
        return .clearComposing
    }

    /// Ends the touch and returns `true` when swipe-left clear already
    /// handled this gesture (suppressing normal single-character deletion).
    mutating func end() -> Bool {
        let consumed = didTriggerSwipeClear
        reset()
        return consumed
    }

    mutating func cancel() {
        reset()
    }

    private mutating func reset() {
        isTracking = false
        startX = 0
        startY = 0
        didTriggerSwipeClear = false
    }
}

// MARK: - Ephemeral Clipboard Quick-Paste Capsule

enum ClipboardCapsuleKind: Equatable, Sendable {
    case verificationCode
    case url
    case text

    var badgeTitle: String {
        switch self {
        case .verificationCode: "验证码"
        case .url: "链接"
        case .text: "剪贴板"
        }
    }

    var symbolName: String {
        switch self {
        case .verificationCode: "key.fill"
        case .url: "link"
        case .text: "doc.on.clipboard"
        }
    }
}

struct ClipboardCapsuleItem: Equatable, Sendable {
    let kind: ClipboardCapsuleKind
    let insertText: String
    let previewText: String
}

enum ClipboardCapsuleClassifier {
    static let maximumClipboardLength = 4_096
    static let maximumPreviewLength = 24

    private static let otpKeywords = [
        "验证码", "校验码", "动态码", "确认码", "安全码", "取件码",
        "verification code", "verify code", "security code",
        "passcode", "one-time", "otp", "code"
    ]

    static func classify(_ rawText: String?) -> ClipboardCapsuleItem? {
        guard let rawText, !rawText.isEmpty, rawText.count <= maximumClipboardLength else {
            return nil
        }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let otp = extractVerificationCode(from: trimmed) {
            return ClipboardCapsuleItem(
                kind: .verificationCode,
                insertText: otp,
                previewText: otp
            )
        }

        if isURL(trimmed) {
            return ClipboardCapsuleItem(
                kind: .url,
                insertText: trimmed,
                previewText: formatURLPreview(trimmed)
            )
        }

        return ClipboardCapsuleItem(
            kind: .text,
            insertText: rawText,
            previewText: formatTextPreview(trimmed)
        )
    }

    private static func extractVerificationCode(from trimmed: String) -> String? {
        // 1. Standalone 4-8 digit code (optionally grouped by spaces or hyphens, e.g. "123 456" or "123-456").
        if trimmed.count <= 12,
           trimmed.unicodeScalars.allSatisfy({
               ($0.value >= 48 && $0.value <= 57) || $0 == " " || $0 == "-"
           }) {
            let digits = String(trimmed.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 })
            if (4...8).contains(digits.count) {
                return digits
            }
        }

        // 2. Short message containing an OTP keyword plus a 4-8 digit numeric token.
        guard trimmed.count <= 240 else { return nil }
        let lowercased = trimmed.lowercased()
        guard otpKeywords.contains(where: { lowercased.contains($0) }) else { return nil }

        var digitRuns = [String]()
        var current = ""
        for scalar in trimmed.unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                current.unicodeScalars.append(scalar)
            } else {
                if !current.isEmpty {
                    digitRuns.append(current)
                    current = ""
                }
            }
        }
        if !current.isEmpty { digitRuns.append(current) }
        return digitRuns.first { (4...8).contains($0.count) }
    }

    private static func isURL(_ trimmed: String) -> Bool {
        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        let lowercased = trimmed.lowercased()
        if lowercased.hasPrefix("https://") || lowercased.hasPrefix("http://") {
            guard let url = URL(string: trimmed),
                  let host = url.host, !host.isEmpty, host.contains(".") else {
                return false
            }
            return true
        }
        if lowercased.hasPrefix("www.") {
            let remainder = String(trimmed.dropFirst(4))
            guard let firstSegment = remainder.split(separator: "/").first,
                  firstSegment.contains("."), !firstSegment.hasPrefix("."), !firstSegment.hasSuffix(".") else {
                return false
            }
            return true
        }
        return false
    }

    private static func formatURLPreview(_ url: String) -> String {
        var display = url
        if display.lowercased().hasPrefix("https://") {
            display = String(display.dropFirst("https://".count))
        } else if display.lowercased().hasPrefix("http://") {
            display = String(display.dropFirst("http://".count))
        }
        return truncate(display, limit: maximumPreviewLength)
    }

    private static func formatTextPreview(_ trimmed: String) -> String {
        let collapsed = trimmed
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return truncate(collapsed, limit: maximumPreviewLength)
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))) + "…"
    }
}

/// Ephemeral in-memory state machine for clipboard quick-paste.
/// Enforces changeCount deduplication (no repeated pasteboard reads) and
/// immediate in-memory wipe on paste, dismiss, or auto-expiration.
struct ClipboardCapsuleStateMachine: Sendable {
    let autoDismissDuration: TimeInterval
    private(set) var lastObservedChangeCount: Int?
    private(set) var activeItem: ClipboardCapsuleItem?
    private(set) var activeSince: TimeInterval?

    init(autoDismissDuration: TimeInterval = 14.0, initialObservedChangeCount: Int? = nil) {
        self.autoDismissDuration = autoDismissDuration
        self.lastObservedChangeCount = initialObservedChangeCount
    }

    /// Returns `true` only when reading `UIPasteboard.general.string` is permitted
    /// and `changeCount` has strictly advanced since the last observed value.
    /// `hasStrings` is lazily evaluated only after `changeCount` advances so
    /// unchanged keystrokes never trigger extra pasteboard IPC.
    mutating func shouldReadPasteboard(
        changeCount: Int,
        hasFullAccess: Bool,
        hasStrings: @autoclosure () -> Bool,
        isEnabled: Bool
    ) -> Bool {
        guard isEnabled, hasFullAccess else { return false }
        if let last = lastObservedChangeCount {
            guard changeCount > last else { return false }
        }
        lastObservedChangeCount = changeCount
        guard hasStrings() else { return false }
        return true
    }

    @discardableResult
    mutating func present(rawClipboardText: String?, now: TimeInterval) -> ClipboardCapsuleItem? {
        guard let item = ClipboardCapsuleClassifier.classify(rawClipboardText) else {
            dismiss()
            return nil
        }
        activeItem = item
        activeSince = now
        return item
    }

    /// Returns the text to insert and immediately wipes all in-memory clipboard state.
    mutating func consumeForPaste() -> String? {
        let text = activeItem?.insertText
        dismiss()
        return text
    }

    /// Immediately wipes all in-memory clipboard state.
    mutating func dismiss() {
        activeItem = nil
        activeSince = nil
    }

    /// Auto-dismisses and wipes state if the display duration has elapsed.
    mutating func checkAutoDismiss(now: TimeInterval) -> Bool {
        guard activeItem != nil, let since = activeSince else { return false }
        guard now - since >= autoDismissDuration else { return false }
        dismiss()
        return true
    }
}

// MARK: - Bidirectional User Data Folder Synchronizer

struct UserDataFolderSynchronizer: Sendable {
    struct SyncReport: Equatable, Sendable {
        let pushedLocalShard: Bool
        let pulledRemoteShards: Int
        let mergedCustomWords: Bool
        let timestamp: Date
    }

    private struct SyncCustomRecord {
        var text: String
        var code: String
        var weight: Int?
        var updatedAt: Int64
        var deleted: Bool
    }

    static func synchronize(
        localUserData: URL,
        remoteFolder: URL,
        localDeviceId: String,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> SyncReport {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: localUserData, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: remoteFolder, withIntermediateDirectories: true)

        let localShardName = "user_frequency.\(localDeviceId).tsv"
        let localShard = localUserData.appendingPathComponent(localShardName)
        let remoteLocalShard = remoteFolder.appendingPathComponent(localShardName)
        var pushedLocalShard = false
        if fileManager.fileExists(atPath: localShard.path),
           let localData = try? Data(contentsOf: localShard) {
            let remoteData = try? Data(contentsOf: remoteLocalShard)
            if remoteData != localData {
                try localData.write(to: remoteLocalShard, options: .atomic)
                pushedLocalShard = true
            }
        }

        var pulledRemoteShards = 0
        if let remoteItems = try? fileManager.contentsOfDirectory(
            at: remoteFolder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for remoteItem in remoteItems {
                let name = remoteItem.lastPathComponent
                guard isFrequencyShardFilename(name), name != localShardName else { continue }
                guard let remoteData = try? Data(contentsOf: remoteItem) else { continue }
                let localDest = localUserData.appendingPathComponent(name)
                let localData = try? Data(contentsOf: localDest)
                if localData != remoteData {
                    try remoteData.write(to: localDest, options: .atomic)
                    pulledRemoteShards += 1
                }
            }
        }

        let mergedCustomWords = try mergeCustomWords(
            localUserData: localUserData,
            remoteFolder: remoteFolder,
            now: now
        )

        return SyncReport(
            pushedLocalShard: pushedLocalShard,
            pulledRemoteShards: pulledRemoteShards,
            mergedCustomWords: mergedCustomWords,
            timestamp: Date(timeIntervalSince1970: TimeInterval(now))
        )
    }

    private static func isFrequencyShardFilename(_ name: String) -> Bool {
        if name == "user_frequency.tsv" { return true }
        return name.hasPrefix("user_frequency.") && name.hasSuffix(".tsv")
            && name.count > "user_frequency..tsv".count
    }

    private static func isCustomWordsFileOrConflict(_ name: String) -> Bool {
        if name == "custom_words.tsv" { return true }
        guard name.hasSuffix(".tsv") else { return false }
        return name.hasPrefix("custom_words ")
            || name.hasPrefix("custom_words-")
            || name.hasPrefix("custom_words.sync-conflict-")
    }

    private static func mergeCustomWords(
        localUserData: URL,
        remoteFolder: URL,
        now: Int64
    ) throws -> Bool {
        let fileManager = FileManager.default
        let localMain = localUserData.appendingPathComponent("custom_words.tsv")
        let remoteMain = remoteFolder.appendingPathComponent("custom_words.tsv")

        func collectFiles(in dir: URL) -> [URL] {
            guard let items = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return [] }
            return items
                .filter { isCustomWordsFileOrConflict($0.lastPathComponent) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        let localFiles = collectFiles(in: localUserData)
        let remoteFiles = collectFiles(in: remoteFolder)
        guard !localFiles.isEmpty || !remoteFiles.isEmpty else { return false }

        let retentionCutoff = now - 90 * 86_400
        var byKey = [String: SyncCustomRecord]()
        var order = [String]()
        var comments = [String]()
        var seenComments = Set<String>()

        func ingest(_ fileURL: URL) {
            guard var contents = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
            if contents.hasPrefix("\u{FEFF}") { contents.removeFirst() }
            let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path)
            let mtime = Int64((attrs?[.modificationDate] as? Date ?? Date(timeIntervalSince1970: TimeInterval(now))).timeIntervalSince1970)
            for rawLine in contents.split(whereSeparator: \.isNewline) {
                let line = String(rawLine)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("#") || trimmed.hasPrefix("-") {
                    if trimmed != "# 词条<Tab>编码<Tab>可选权重",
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
                let weightField = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespaces) : ""
                let weight: Int? = weightField.isEmpty ? nil : Int(weightField)
                if !weightField.isEmpty && weight == nil { continue }
                let updatedAt: Int64 = fields.count == 5
                    ? (Int64(fields[3].trimmingCharacters(in: .whitespaces)) ?? mtime) : mtime
                let deleted: Bool = fields.count == 5
                    ? (fields[4].trimmingCharacters(in: .whitespaces) == "1") : false
                let key = "\(text)\u{0}\(code)"
                let candidate = SyncCustomRecord(text: text, code: code, weight: weight, updatedAt: updatedAt, deleted: deleted)
                if let existing = byKey[key] {
                    if candidate.updatedAt > existing.updatedAt ||
                        (candidate.updatedAt == existing.updatedAt && candidate.deleted && !existing.deleted) {
                        byKey[key] = candidate
                    }
                } else {
                    byKey[key] = candidate
                    order.append(key)
                }
            }
        }

        for url in localFiles { ingest(url) }
        for url in remoteFiles { ingest(url) }

        var lines = ["# 词条<Tab>编码<Tab>权重<Tab>更新时间<Tab>已删除"]
        lines.append(contentsOf: comments)
        for key in order {
            guard let rec = byKey[key] else { continue }
            if rec.deleted && rec.updatedAt < retentionCutoff { continue }
            let weightText = rec.weight.map(String.init) ?? ""
            lines.append("\(rec.text)\t\(rec.code)\t\(weightText)\t\(rec.updatedAt)\t\(rec.deleted ? 1 : 0)")
        }
        let serialized = lines.joined(separator: "\n") + "\n"

        let localCurrent = try? String(contentsOf: localMain, encoding: .utf8)
        let remoteCurrent = try? String(contentsOf: remoteMain, encoding: .utf8)
        var changed = false
        if localCurrent != serialized {
            try serialized.write(to: localMain, atomically: true, encoding: .utf8)
            changed = true
        }
        if remoteCurrent != serialized {
            try serialized.write(to: remoteMain, atomically: true, encoding: .utf8)
            changed = true
        }
        for url in localFiles where url.lastPathComponent != "custom_words.tsv" {
            try? fileManager.removeItem(at: url)
            changed = true
        }
        for url in remoteFiles where url.lastPathComponent != "custom_words.tsv" {
            try? fileManager.removeItem(at: url)
            changed = true
        }
        return changed
    }
}

enum KeyboardSmartInput {
    struct DirectInputResult: Equatable {
        let text: String
        let cursorBack: Int
    }

    enum TargetLayout: Equatable {
        case letters
        case numbers
    }

    enum EngineKeyRoute: Equatable {
        case none
        case keyCode(Int32, switchToLayout: TargetLayout?)
    }

    /// Routes soft-keyboard symbol/punctuation taps into the Swift input engine
    /// when starting or continuing `=` calculator mode, `;` prefix command mode,
    /// or an active Chinese composition.
    static func routeToEngine(
        keyTitle: String,
        usesChineseSymbols: Bool,
        hasActiveComposition: Bool,
        activeComposition: String,
        isSymbolsLayout: Bool
    ) -> EngineKeyRoute {
        guard usesChineseSymbols else { return .none }

        let isCalculatorMode = hasActiveComposition && activeComposition.hasPrefix("=")

        if !hasActiveComposition {
            if keyTitle == "=" {
                return .keyCode(0x3D, switchToLayout: isSymbolsLayout ? .numbers : nil)
            }
            if keyTitle == ";" || keyTitle == "；" {
                return .keyCode(0x3B, switchToLayout: .letters)
            }
            return .none
        }

        if isCalculatorMode {
            switch keyTitle {
            case "。": return .keyCode(0x2E, switchToLayout: nil)
            case "（": return .keyCode(0x28, switchToLayout: nil)
            case "）": return .keyCode(0x29, switchToLayout: nil)
            case "，": return .keyCode(0x2C, switchToLayout: nil)
            default: break
            }
        } else {
            switch keyTitle {
            case "，": return .keyCode(0x2C, switchToLayout: nil)
            case "。": return .keyCode(0x2E, switchToLayout: nil)
            case "？": return .keyCode(0x3F, switchToLayout: nil)
            case "！": return .keyCode(0x21, switchToLayout: nil)
            case "：": return .keyCode(0x3A, switchToLayout: nil)
            case "；": return .keyCode(0x3B, switchToLayout: nil)
            case "（": return .keyCode(0x28, switchToLayout: nil)
            case "）": return .keyCode(0x29, switchToLayout: nil)
            case "【": return .keyCode(0x5B, switchToLayout: nil)
            case "】": return .keyCode(0x5D, switchToLayout: nil)
            case "《": return .keyCode(0x3C, switchToLayout: nil)
            case "》": return .keyCode(0x3E, switchToLayout: nil)
            default: break
            }
        }

        if keyTitle.unicodeScalars.count == 1,
           let scalar = keyTitle.unicodeScalars.first,
           scalar.isASCII,
           scalar.value >= 0x20, scalar.value <= 0x7E {
            return .keyCode(Int32(bitPattern: scalar.value), switchToLayout: nil)
        }

        return .none
    }

    /// Transforms a direct soft-keyboard insertion (not handled by engine composition)
    /// for smart half-width punctuation after ASCII digits and optional paired-symbol
    /// auto-completion with caret rewind.
    static func transformDirectInput(
        rawText: String,
        contextBeforeInput: String?,
        usesChineseSymbols: Bool,
        autoPairPunctuation: Bool
    ) -> DirectInputResult {
        if usesChineseSymbols,
           let last = contextBeforeInput?.last,
           last.isASCII, last.isNumber {
            if rawText == "。" {
                return DirectInputResult(text: ".", cursorBack: 0)
            }
            if rawText == "：" {
                return DirectInputResult(text: ":", cursorBack: 0)
            }
        }

        if autoPairPunctuation {
            switch rawText {
            case "（": return DirectInputResult(text: "（）", cursorBack: 1)
            case "【": return DirectInputResult(text: "【】", cursorBack: 1)
            case "《": return DirectInputResult(text: "《》", cursorBack: 1)
            case "“”": return DirectInputResult(text: "“”", cursorBack: 1)
            case "‘’": return DirectInputResult(text: "‘’", cursorBack: 1)
            case "(":  return DirectInputResult(text: "()", cursorBack: 1)
            case "[":  return DirectInputResult(text: "[]", cursorBack: 1)
            case "{":  return DirectInputResult(text: "{}", cursorBack: 1)
            case "\"": return DirectInputResult(text: "\"\"", cursorBack: 1)
            case "'":  return DirectInputResult(text: "''", cursorBack: 1)
            default: break
            }
        }

        return DirectInputResult(text: rawText, cursorBack: 0)
    }
}

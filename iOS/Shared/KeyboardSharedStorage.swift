import Foundation

enum KeyboardSharedPreferences {
    static let appGroupIdentifier = "group.com.shendongchun.windwhisper"
    static let schemaKey = "schema"
    static let hapticIntensityKey = "hapticIntensity"
    static let defaultHapticIntensity = 0.9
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

    static func normalizedHapticIntensity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultHapticIntensity }
        return min(max(value, 0), 1)
    }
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

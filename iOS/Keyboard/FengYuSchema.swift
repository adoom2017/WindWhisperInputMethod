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

    var usesXiaoheDoublePinyin: Bool {
        switch self {
        case .flypy, .flypyPhonetic:
            return true
        case .fullPinyin:
            return false
        }
    }
}

/// Xiaohe (小鹤) double-pinyin keycap corner hints matching
/// `NativeDictionary.flypySyllable` in `Core/SwiftAdapter/InputService.swift`.
enum XiaoheKeycapHints {
    /// Non-identity initial/final mappings for each lowercase ASCII letter key.
    /// Keys `a` and `e` map only to themselves, so they have no corner hint.
    static let hintsByKey: [String: String] = [
        "q": "iu",
        "w": "ei",
        "r": "uan",
        "t": "üe",
        "y": "un",
        "u": "sh",
        "i": "ch",
        "o": "uo",
        "p": "ie",
        "s": "ong·iong",
        "d": "ai",
        "f": "en",
        "g": "eng",
        "h": "ang",
        "j": "an",
        "k": "ing·uai",
        "l": "iang·uang",
        "z": "ou",
        "x": "ia·ua",
        "c": "ao",
        "v": "zh·ui",
        "b": "in",
        "n": "iao",
        "m": "ian",
    ]

    static func hint(for key: String) -> String? {
        guard key.count == 1 else { return nil }
        return hintsByKey[key.lowercased()]
    }

    static func shouldShowHints(
        schema: FengYuSchema,
        isASCIIMode: Bool,
        isLettersLayout: Bool,
        isShifted: Bool,
        isEnabled: Bool
    ) -> Bool {
        isEnabled
            && schema.usesXiaoheDoublePinyin
            && !isASCIIMode
            && isLettersLayout
            && !isShifted
    }
}

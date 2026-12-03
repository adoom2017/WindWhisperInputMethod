import AppKit

struct CandidateAccessibilityEnvironment: Equatable, Sendable {
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let reduceMotion: Bool

    static var current: CandidateAccessibilityEnvironment {
        let workspace = NSWorkspace.shared
        return CandidateAccessibilityEnvironment(
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion
        )
    }
}

enum CandidateTextRole: Equatable, Sendable {
    case primary
    case comment
    case shortcut(highlighted: Bool)
    case pageLabel
    case preedit
}

struct CandidateTextRun: Equatable, Sendable {
    let text: String
    let isEnglish: Bool
}

struct CandidateWindowTypography: Equatable, Sendable {
    let chineseFontName: String
    let englishFontName: String
    let primaryFontSize: CGFloat
    let commentFontSize: CGFloat
    let shortcutFontSize: CGFloat

    static func splitRuns(_ text: String) -> [CandidateTextRun] {
        guard !text.isEmpty else {
            return []
        }
        var runs = [CandidateTextRun]()
        var currentText = ""
        var currentIsEnglish: Bool?

        for scalar in text.unicodeScalars {
            let isEnglish = Self.usesEnglishFont(scalar)
            if let existing = currentIsEnglish, existing != isEnglish {
                runs.append(CandidateTextRun(text: currentText, isEnglish: existing))
                currentText = ""
            }
            currentIsEnglish = isEnglish
            currentText.unicodeScalars.append(scalar)
        }
        if let existing = currentIsEnglish, !currentText.isEmpty {
            runs.append(CandidateTextRun(text: currentText, isEnglish: existing))
        }
        return runs
    }

    /// ASCII, digits, and basic/extended Latin use the configured English font;
    /// CJK characters, Chinese punctuation, and other scripts use the Chinese font.
    static func usesEnglishFont(_ scalar: UnicodeScalar) -> Bool {
        scalar.value <= 0x024F
    }

    static func resolveFont(
        named rawName: String,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        monospacedDigits: Bool = false
    ) -> NSFont {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if let direct = NSFont(name: trimmed, size: size) {
                if weight >= .semibold {
                    return NSFontManager.shared.convert(direct, toHaveTrait: .boldFontMask)
                }
                return direct
            }
            let traits: NSFontTraitMask = weight >= .semibold ? .boldFontMask : []
            let fontWeight = weight >= .semibold ? 9 : 5
            if let byFamily = NSFontManager.shared.font(
                withFamily: trimmed,
                traits: traits,
                weight: fontWeight,
                size: size
            ) {
                return byFamily
            }
        }
        if monospacedDigits {
            return NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    func fonts(for role: CandidateTextRole) -> (chinese: NSFont, english: NSFont) {
        switch role {
        case .primary:
            return (
                Self.resolveFont(named: chineseFontName, size: primaryFontSize),
                Self.resolveFont(named: englishFontName, size: primaryFontSize)
            )
        case .comment, .preedit:
            return (
                Self.resolveFont(named: chineseFontName, size: commentFontSize),
                Self.resolveFont(named: englishFontName, size: commentFontSize)
            )
        case let .shortcut(highlighted):
            let weight: NSFont.Weight = highlighted ? .semibold : .regular
            return (
                Self.resolveFont(
                    named: chineseFontName,
                    size: shortcutFontSize,
                    weight: weight,
                    monospacedDigits: true
                ),
                Self.resolveFont(
                    named: englishFontName,
                    size: shortcutFontSize,
                    weight: weight,
                    monospacedDigits: true
                )
            )
        case .pageLabel:
            return (
                Self.resolveFont(
                    named: chineseFontName,
                    size: commentFontSize,
                    monospacedDigits: true
                ),
                Self.resolveFont(
                    named: englishFontName,
                    size: commentFontSize,
                    monospacedDigits: true
                )
            )
        }
    }

    func attributedString(
        for text: String,
        role: CandidateTextRole,
        color: NSColor? = nil,
        paragraphStyle: NSParagraphStyle? = nil
    ) -> NSAttributedString {
        guard !text.isEmpty else {
            return NSAttributedString()
        }
        let pair = fonts(for: role)
        let result = NSMutableAttributedString()
        for run in Self.splitRuns(text) {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: run.isEnglish ? pair.english : pair.chinese,
            ]
            if let color {
                attributes[.foregroundColor] = color
            }
            if let paragraphStyle {
                attributes[.paragraphStyle] = paragraphStyle
            }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return result
    }

    func measure(_ text: String, role: CandidateTextRole) -> NSSize {
        guard !text.isEmpty else {
            return .zero
        }
        return attributedString(for: text, role: role).size()
    }

    func maximumLineHeight(for role: CandidateTextRole) -> CGFloat {
        let pair = fonts(for: role)
        let chineseHeight = pair.chinese.ascender - pair.chinese.descender + pair.chinese.leading
        let englishHeight = pair.english.ascender - pair.english.descender + pair.english.leading
        return max(chineseHeight, englishHeight)
    }

    func minimumDescender(for role: CandidateTextRole) -> CGFloat {
        let pair = fonts(for: role)
        return min(pair.chinese.descender, pair.english.descender)
    }
}

struct CandidateWindowTheme: Equatable, Sendable {
    let reduceTransparency: Bool
    let increaseContrast: Bool
    let density: CandidateLayoutDensity
    let cornerRadius: CGFloat
    let highlightCornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let candidateHeight: CGFloat
    let preeditHeight: CGFloat
    let candidateSpacing: CGFloat
    let candidateHorizontalPadding: CGFloat
    let shortcutWidth: CGFloat
    let minimumCandidateWidth: CGFloat
    let maximumCandidateWidth: CGFloat
    let minimumPanelWidth: CGFloat
    let maximumPanelWidth: CGFloat
    let maximumVerticalPanelWidth: CGFloat
    let pageIndicatorWidth: CGFloat
    let primaryFontSize: CGFloat
    let commentFontSize: CGFloat
    let shortcutFontSize: CGFloat
    let chineseFontName: String
    let englishFontName: String
    let animationDuration: TimeInterval

    /// Base width reserved for the index digit and the gap that follows it.
    static let shortcutWidth: CGFloat = 10
    static let shortcutGap: CGFloat = 5
    static let commentGap: CGFloat = 6
    static let highlightCornerRadius: CGFloat = 5

    var typography: CandidateWindowTypography {
        CandidateWindowTypography(
            chineseFontName: chineseFontName,
            englishFontName: englishFontName,
            primaryFontSize: primaryFontSize,
            commentFontSize: commentFontSize,
            shortcutFontSize: shortcutFontSize
        )
    }

    static func system(
        environment: CandidateAccessibilityEnvironment,
        settings: FengYuSettingsSnapshot = .defaults
    ) -> CandidateWindowTheme {
        let configuredRadius = CGFloat(
            FengYuSettingsSnapshot.clampedCornerRadius(settings.candidateCornerRadius)
        )
        let cornerRadius = environment.increaseContrast
            ? max(configuredRadius - 2, 0)
            : configuredRadius
        let highlightCornerRadius = min(max(cornerRadius - 3, 0), 8)
        let padding = CGFloat(FengYuSettingsSnapshot.clampedPadding(settings.candidatePadding))

        let baseCandidateHeight: CGFloat
        let candidateSpacing: CGFloat
        let candidateHorizontalPadding: CGFloat
        let minimumCandidateWidth: CGFloat
        let minimumPanelWidth: CGFloat
        let primaryFontSize: CGFloat
        let commentFontSize: CGFloat
        let shortcutFontSize: CGFloat
        let verticalAllowance: CGFloat

        switch settings.candidateLayoutDensity {
        case .compact:
            baseCandidateHeight = 24
            candidateSpacing = 1
            candidateHorizontalPadding = 6
            minimumCandidateWidth = 44
            minimumPanelWidth = 140
            primaryFontSize = 15
            commentFontSize = 11
            shortcutFontSize = 11
            verticalAllowance = 4
        case .standard:
            baseCandidateHeight = 30
            candidateSpacing = 2
            candidateHorizontalPadding = 8
            minimumCandidateWidth = 52
            minimumPanelWidth = 160
            primaryFontSize = 16
            commentFontSize = 12
            shortcutFontSize = 12
            verticalAllowance = 6
        case .relaxed:
            baseCandidateHeight = 34
            candidateSpacing = 4
            candidateHorizontalPadding = 11
            minimumCandidateWidth = 58
            minimumPanelWidth = 176
            primaryFontSize = 16
            commentFontSize = 12
            shortcutFontSize = 12
            verticalAllowance = 8
        }

        let chineseFontName = FengYuSettingsSnapshot.normalizedFontName(settings.chineseFontName)
        let englishFontName = FengYuSettingsSnapshot.normalizedFontName(settings.englishFontName)
        let typography = CandidateWindowTypography(
            chineseFontName: chineseFontName,
            englishFontName: englishFontName,
            primaryFontSize: primaryFontSize,
            commentFontSize: commentFontSize,
            shortcutFontSize: shortcutFontSize
        )

        let primaryLineHeight = ceil(typography.maximumLineHeight(for: .primary))
        let candidateHeight = max(baseCandidateHeight, primaryLineHeight + verticalAllowance)
        let preeditLineHeight = ceil(typography.maximumLineHeight(for: .preedit))
        let preeditHeight = max(preeditLineHeight + 6, 20)
        let measuredShortcutWidth = ceil(typography.measure("8", role: .shortcut(highlighted: true)).width)
        let shortcutWidth = max(Self.shortcutWidth, measuredShortcutWidth)

        return CandidateWindowTheme(
            reduceTransparency: environment.reduceTransparency,
            increaseContrast: environment.increaseContrast,
            density: settings.candidateLayoutDensity,
            cornerRadius: cornerRadius,
            highlightCornerRadius: highlightCornerRadius,
            horizontalPadding: padding,
            verticalPadding: padding,
            candidateHeight: candidateHeight,
            preeditHeight: preeditHeight,
            candidateSpacing: candidateSpacing,
            candidateHorizontalPadding: candidateHorizontalPadding,
            shortcutWidth: shortcutWidth,
            minimumCandidateWidth: minimumCandidateWidth,
            maximumCandidateWidth: 220,
            minimumPanelWidth: minimumPanelWidth,
            maximumPanelWidth: 760,
            maximumVerticalPanelWidth: 420,
            pageIndicatorWidth: 64,
            primaryFontSize: primaryFontSize,
            commentFontSize: commentFontSize,
            shortcutFontSize: shortcutFontSize,
            chineseFontName: chineseFontName,
            englishFontName: englishFontName,
            animationDuration: environment.reduceMotion ? 0 : 0.08
        )
    }

    var contentChromeWidth: CGFloat {
        candidateHorizontalPadding * 2 + shortcutWidth + Self.shortcutGap
    }

    /// The system material only tints the panel; this near-opaque surface keeps
    /// glyph contrast stable over bright or busy content behind the window.
    var panelBackgroundColor: NSColor {
        reduceTransparency ? FengYuPalette.surface : FengYuPalette.surfaceTranslucent
    }

    var panelBorderColor: NSColor {
        increaseContrast ? .separatorColor : FengYuPalette.border
    }

    var panelBorderWidth: CGFloat {
        increaseContrast ? 1.5 : 1
    }

    var highlightColor: NSColor {
        increaseContrast ? FengYuPalette.highlightFillStrong : FengYuPalette.highlightFill
    }
}

/// Brand palette shared by the candidate window and the input mode indicator.
/// Values mirror docs/DESIGN_SYSTEM.md.
enum FengYuPalette {
    nonisolated(unsafe) static let surface = dynamic(light: 0xFAFAF8, dark: 0x252629)
    nonisolated(unsafe) static let surfaceTranslucent = dynamic(light: 0xFAFAF8, dark: 0x252629, alpha: 0.9)
    nonisolated(unsafe) static let border = dynamic(light: 0xDEDED9, dark: 0x3A3C40)
    nonisolated(unsafe) static let textPrimary = dynamic(light: 0x1F2023, dark: 0xECEDEF)
    nonisolated(unsafe) static let textSecondary = dynamic(light: 0x6E7076, dark: 0x9A9DA3)
    nonisolated(unsafe) static let textTertiary = dynamic(light: 0x85878D, dark: 0x7E8187)
    nonisolated(unsafe) static let accent = dynamic(light: 0x2F6B8A, dark: 0x86B6CF)
    nonisolated(unsafe) static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x13232C)
    nonisolated(unsafe) static let highlightFill = dynamic(light: 0xE4EDF1, dark: 0x33434D)
    nonisolated(unsafe) static let highlightFillStrong = dynamic(light: 0xCCDDE6, dark: 0x3F5664)
    nonisolated(unsafe) static let highlightText = dynamic(light: 0x163F55, dark: 0xE3EEF4)

    private static func dynamic(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return color(isDark ? dark : light, alpha: alpha)
        }
    }

    private static func color(_ hex: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

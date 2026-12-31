import Carbon
import Foundation
import InputMethodKit

struct ContextSnapshot: Equatable, Sendable {
    let left: String
    let right: String?
    let isSecureOrRestricted: Bool
}

/// Safely reads text immediately preceding (and optionally following) the caret
/// from an IMKit client without requiring Accessibility or Input Monitoring
/// permissions. Falls back to the session's own recently committed text when a
/// host app declines `attributedSubstring(from:)`, while respecting secure input
/// fields and terminal applications.
final class ContextReader: @unchecked Sendable {
    private static let maximumLeftUTF16Units = 64
    private static let maximumRightUTF16Units = 32
    private static let maximumFallbackCharacters = 64

    static let restrictedBundleIdentifiers: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "com.github.wez.wezterm",
        "org.alacritty",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "co.zeit.hyper",
        "org.tabby",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
    ]

    private let lock = NSLock()
    private var recentCommittedContext = ""

    static func isRestrictedClient(
        bundleIdentifier: String?,
        isSecureInput: Bool = IsSecureEventInputEnabled()
    ) -> Bool {
        if isSecureInput {
            return true
        }
        guard let bundleID = bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !bundleID.isEmpty
        else {
            return false
        }
        return restrictedBundleIdentifiers.contains { $0.lowercased() == bundleID }
    }

    func recordCommittedText(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        recentCommittedContext.append(text)
        if recentCommittedContext.count > Self.maximumFallbackCharacters {
            recentCommittedContext = String(
                recentCommittedContext.suffix(Self.maximumFallbackCharacters)
            )
        }
    }

    func resetFallbackContext() {
        lock.lock()
        recentCommittedContext = ""
        lock.unlock()
    }

    func currentFallbackContext() -> String {
        lock.lock()
        defer { lock.unlock() }
        return recentCommittedContext
    }

    func readContext(from client: IMKTextInput?, readRight: Bool = false) -> ContextSnapshot {
        if Self.isRestrictedClient(bundleIdentifier: client?.bundleIdentifier()) {
            resetFallbackContext()
            return ContextSnapshot(left: "", right: nil, isSecureOrRestricted: true)
        }

        let fallback = currentFallbackContext()
        guard let client else {
            return ContextSnapshot(left: fallback, right: nil, isSecureOrRestricted: false)
        }

        let selectedRange = client.selectedRange()
        guard selectedRange.location != NSNotFound,
            selectedRange.location < Int.max / 2
        else {
            return ContextSnapshot(left: fallback, right: nil, isSecureOrRestricted: false)
        }

        let markedRange = client.markedRange()
        let anchorLocation: Int
        if markedRange.location != NSNotFound,
            markedRange.location < Int.max / 2,
            markedRange.location <= selectedRange.location
        {
            anchorLocation = markedRange.location
        } else {
            anchorLocation = selectedRange.location
        }

        var left = ""
        if anchorLocation > 0 {
            let length = min(anchorLocation, Self.maximumLeftUTF16Units)
            let range = NSRange(location: anchorLocation - length, length: length)
            if let extracted = client.attributedSubstring(from: range)?.string, !extracted.isEmpty {
                left = Self.trimLeadingUnpairedLowSurrogate(extracted)
            }
        }

        var right: String?
        if readRight, selectedRange.length == 0 {
            let rightStart: Int
            if markedRange.location != NSNotFound,
               markedRange.length != NSNotFound,
               markedRange.location < Int.max / 2,
               markedRange.length < Int.max / 2
            {
                rightStart = NSMaxRange(markedRange)
            } else {
                rightStart = NSMaxRange(selectedRange)
            }
            let totalLength = client.length()
            if totalLength > rightStart, totalLength < Int.max / 2 {
                let rightLen = min(totalLength - rightStart, Self.maximumRightUTF16Units)
                if rightLen > 0 {
                    let range = NSRange(location: rightStart, length: rightLen)
                    if let tail = client.attributedSubstring(from: range)?.string, !tail.isEmpty {
                        let cleaned = Self.trimTrailingUnpairedHighSurrogate(tail)
                        if !cleaned.isEmpty {
                            right = cleaned
                        }
                    }
                }
            }
        }

        if left.isEmpty && anchorLocation > 0 && !fallback.isEmpty {
            left = fallback
        }
        return ContextSnapshot(left: left, right: right, isSecureOrRestricted: false)
    }

    private static func trimLeadingUnpairedLowSurrogate(_ string: String) -> String {
        var units = ArraySlice(string.utf16)
        while let first = units.first, (0xDC00...0xDFFF).contains(first) {
            units = units.dropFirst()
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func trimTrailingUnpairedHighSurrogate(_ string: String) -> String {
        var units = ArraySlice(string.utf16)
        while let last = units.last, (0xD800...0xDBFF).contains(last) {
            units = units.dropLast()
        }
        return String(decoding: units, as: UTF16.self)
    }
}

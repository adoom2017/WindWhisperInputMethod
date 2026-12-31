import XCTest

final class KeyboardFeatureUnitTests: XCTestCase {

    // MARK: - Spacebar Cursor Trackpad State Machine

    func testSpacebarSmallTapDoesNotActivateTrackpad() {
        var machine = SpacebarTrackpadStateMachine(activationThreshold: 14, stepDistance: 11)
        machine.begin(x: 150, y: 20, canActivate: true)

        let update = machine.move(x: 155, y: 22)
        XCTAssertFalse(update.didActivate)
        XCTAssertEqual(update.characterSteps, 0)
        XCTAssertFalse(machine.isActive)

        let consumed = machine.end()
        XCTAssertFalse(consumed, "Normal space tap must not be suppressed")
    }

    func testSpacebarHorizontalDragActivatesAndSteps() {
        var machine = SpacebarTrackpadStateMachine(activationThreshold: 14, stepDistance: 11)
        machine.begin(x: 100, y: 20, canActivate: true)

        // Sub-threshold movement.
        XCTAssertEqual(machine.move(x: 110, y: 20), .init(didActivate: false, characterSteps: 0))

        // Crosses +14pt threshold -> activates and emits +1 step immediately.
        XCTAssertEqual(machine.move(x: 114, y: 20), .init(didActivate: true, characterSteps: 1))
        XCTAssertTrue(machine.isActive)

        // Accumulates +5pt (not enough for a step yet).
        XCTAssertEqual(machine.move(x: 119, y: 20), .init(didActivate: false, characterSteps: 0))

        // Accumulates +6pt more -> total +11pt -> +1 step.
        XCTAssertEqual(machine.move(x: 125, y: 20), .init(didActivate: false, characterSteps: 1))

        // Reverse direction by -22pt -> -2 steps.
        XCTAssertEqual(machine.move(x: 103, y: 20), .init(didActivate: false, characterSteps: -2))

        XCTAssertTrue(machine.end(), "Activated trackpad drag must suppress space insertion")
        XCTAssertFalse(machine.isActive)
    }

    func testSpacebarFastFlickEmitsMultipleSteps() {
        var machine = SpacebarTrackpadStateMachine(activationThreshold: 14, stepDistance: 11)
        machine.begin(x: 200, y: 20, canActivate: true)

        // Jump -47pt in one move: 1 step for -14pt + 3 steps for remaining -33pt = -4.
        let update = machine.move(x: 153, y: 20)
        XCTAssertTrue(update.didActivate)
        XCTAssertEqual(update.characterSteps, -4)
        XCTAssertTrue(machine.end())
    }

    func testSpacebarVerticalSwipeLocksOutTrackpad() {
        var machine = SpacebarTrackpadStateMachine(activationThreshold: 14, stepDistance: 11)
        machine.begin(x: 100, y: 50, canActivate: true)

        XCTAssertEqual(machine.move(x: 105, y: 20), .init(didActivate: false, characterSteps: 0))
        // Subsequent horizontal movement must stay disabled for this touch.
        XCTAssertEqual(machine.move(x: 180, y: 20), .init(didActivate: false, characterSteps: 0))
        XCTAssertFalse(machine.end())
    }

    func testSpacebarDisabledWhileComposing() {
        var machine = SpacebarTrackpadStateMachine(activationThreshold: 14, stepDistance: 11)
        machine.begin(x: 100, y: 20, canActivate: false)

        let update = machine.move(x: 160, y: 20)
        XCTAssertFalse(update.didActivate)
        XCTAssertEqual(update.characterSteps, 0)
        XCTAssertFalse(machine.isActive)
        XCTAssertFalse(machine.end())
    }

    // MARK: - Backspace Swipe-Left State Machine

    func testBackspaceSwipeLeftClearsComposingOnce() {
        var machine = BackspaceSwipeStateMachine(swipeLeftThreshold: 24)
        machine.begin(x: 340, y: 120, isComposing: true)

        XCTAssertEqual(machine.move(x: 325, y: 120, isComposing: true), .none)
        XCTAssertEqual(machine.move(x: 316, y: 122, isComposing: true), .clearComposing)
        // Must not fire repeatedly during the same touch.
        XCTAssertEqual(machine.move(x: 280, y: 122, isComposing: true), .none)
        XCTAssertTrue(machine.end(), "Swipe-left clear must suppress normal single-char delete")
    }

    func testBackspaceSwipeLeftIgnoredWhenNotComposing() {
        var machine = BackspaceSwipeStateMachine(swipeLeftThreshold: 24)
        machine.begin(x: 340, y: 120, isComposing: false)

        XCTAssertEqual(machine.move(x: 290, y: 120, isComposing: false), .none)
        XCTAssertFalse(machine.end())
    }

    func testBackspaceVerticalOrRightSwipeDoesNotClear() {
        var vertical = BackspaceSwipeStateMachine(swipeLeftThreshold: 24)
        vertical.begin(x: 340, y: 120, isComposing: true)
        XCTAssertEqual(vertical.move(x: 312, y: 80, isComposing: true), .none)
        XCTAssertFalse(vertical.end())

        var right = BackspaceSwipeStateMachine(swipeLeftThreshold: 24)
        right.begin(x: 340, y: 120, isComposing: true)
        XCTAssertEqual(right.move(x: 380, y: 120, isComposing: true), .none)
        XCTAssertFalse(right.end())
    }

    // MARK: - Xiaohe Double-Pinyin Keycap Hints

    func testXiaoheKeycapHintsCompleteTable() {
        let expected: [String: String?] = [
            "q": "iu", "w": "ei", "e": nil, "r": "uan", "t": "üe",
            "y": "un", "u": "sh", "i": "ch", "o": "uo", "p": "ie",
            "a": nil, "s": "ong·iong", "d": "ai", "f": "en", "g": "eng",
            "h": "ang", "j": "an", "k": "ing·uai", "l": "iang·uang",
            "z": "ou", "x": "ia·ua", "c": "ao", "v": "zh·ui", "b": "in",
            "n": "iao", "m": "ian",
        ]
        XCTAssertEqual(expected.count, 26)
        for (key, expectedHint) in expected {
            XCTAssertEqual(XiaoheKeycapHints.hint(for: key), expectedHint, "Mismatch for key '\(key)'")
            XCTAssertEqual(XiaoheKeycapHints.hint(for: key.uppercased()), expectedHint, "Case-insensitive mismatch for '\(key)'")
        }
        XCTAssertNil(XiaoheKeycapHints.hint(for: "1"))
        XCTAssertNil(XiaoheKeycapHints.hint(for: ""))
        XCTAssertNil(XiaoheKeycapHints.hint(for: "ab"))
    }

    func testXiaoheHintsVisibilityRules() {
        XCTAssertTrue(XiaoheKeycapHints.shouldShowHints(
            schema: .flypy, isASCIIMode: false, isLettersLayout: true, isShifted: false, isEnabled: true
        ))
        XCTAssertTrue(XiaoheKeycapHints.shouldShowHints(
            schema: .flypyPhonetic, isASCIIMode: false, isLettersLayout: true, isShifted: false, isEnabled: true
        ))
        XCTAssertFalse(XiaoheKeycapHints.shouldShowHints(
            schema: .fullPinyin, isASCIIMode: false, isLettersLayout: true, isShifted: false, isEnabled: true
        ))
        XCTAssertFalse(XiaoheKeycapHints.shouldShowHints(
            schema: .flypy, isASCIIMode: true, isLettersLayout: true, isShifted: false, isEnabled: true
        ))
        XCTAssertFalse(XiaoheKeycapHints.shouldShowHints(
            schema: .flypy, isASCIIMode: false, isLettersLayout: false, isShifted: false, isEnabled: true
        ))
        XCTAssertFalse(XiaoheKeycapHints.shouldShowHints(
            schema: .flypy, isASCIIMode: false, isLettersLayout: true, isShifted: true, isEnabled: true
        ))
        XCTAssertFalse(XiaoheKeycapHints.shouldShowHints(
            schema: .flypy, isASCIIMode: false, isLettersLayout: true, isShifted: false, isEnabled: false
        ))
    }

    // MARK: - Ephemeral Clipboard Quick-Paste Capsule

    func testClipboardClassifierVerificationCodes() {
        XCTAssertEqual(
            ClipboardCapsuleClassifier.classify("839201"),
            ClipboardCapsuleItem(kind: .verificationCode, insertText: "839201", previewText: "839201")
        )
        XCTAssertEqual(
            ClipboardCapsuleClassifier.classify(" 123-456 "),
            ClipboardCapsuleItem(kind: .verificationCode, insertText: "123456", previewText: "123456")
        )
        XCTAssertEqual(
            ClipboardCapsuleClassifier.classify("【风语】您的验证码为 482910，5分钟内有效。"),
            ClipboardCapsuleItem(kind: .verificationCode, insertText: "482910", previewText: "482910")
        )
        XCTAssertEqual(
            ClipboardCapsuleClassifier.classify("Your verification code is 904812."),
            ClipboardCapsuleItem(kind: .verificationCode, insertText: "904812", previewText: "904812")
        )

        // Non-OTP numbers fall back to plain text.
        XCTAssertEqual(ClipboardCapsuleClassifier.classify("123")?.kind, .text)
        XCTAssertEqual(ClipboardCapsuleClassifier.classify("13800138000")?.kind, .text)
    }

    func testClipboardClassifierURLAndGeneralText() {
        let urlItem = ClipboardCapsuleClassifier.classify("  https://windwhisper.example.com/docs/getting-started  ")
        XCTAssertEqual(urlItem?.kind, .url)
        XCTAssertEqual(urlItem?.insertText, "https://windwhisper.example.com/docs/getting-started")
        XCTAssertTrue(urlItem?.previewText.hasPrefix("windwhisper.example.com") == true)
        XCTAssertLessThanOrEqual(urlItem?.previewText.count ?? 999, ClipboardCapsuleClassifier.maximumPreviewLength)

        let wwwItem = ClipboardCapsuleClassifier.classify("www.apple.com")
        XCTAssertEqual(wwwItem?.kind, .url)
        XCTAssertEqual(wwwItem?.insertText, "www.apple.com")

        let textItem = ClipboardCapsuleClassifier.classify("Hello\n  world   from   WindWhisper keyboard!")
        XCTAssertEqual(textItem?.kind, .text)
        XCTAssertEqual(textItem?.insertText, "Hello\n  world   from   WindWhisper keyboard!")
        XCTAssertEqual(textItem?.previewText.contains("\n"), false)
        XCTAssertLessThanOrEqual(textItem?.previewText.count ?? 999, ClipboardCapsuleClassifier.maximumPreviewLength)

        XCTAssertNil(ClipboardCapsuleClassifier.classify(nil))
        XCTAssertNil(ClipboardCapsuleClassifier.classify(""))
        XCTAssertNil(ClipboardCapsuleClassifier.classify("   \n\t  "))
        XCTAssertNil(ClipboardCapsuleClassifier.classify(String(repeating: "a", count: 5000)))
    }

    func testClipboardStateMachineChangeCountDedupAndPrivacyWipe() {
        var machine = ClipboardCapsuleStateMachine(autoDismissDuration: 14.0)

        // Disabled or missing Full Access must never read pasteboard or query hasStrings.
        var hasStringsEvaluations = 0
        func checkHasStrings(_ value: Bool) -> Bool {
            hasStringsEvaluations += 1
            return value
        }
        XCTAssertFalse(machine.shouldReadPasteboard(changeCount: 1, hasFullAccess: false, hasStrings: checkHasStrings(true), isEnabled: true))
        XCTAssertFalse(machine.shouldReadPasteboard(changeCount: 1, hasFullAccess: true, hasStrings: checkHasStrings(true), isEnabled: false))
        XCTAssertEqual(hasStringsEvaluations, 0, "hasStrings must not be queried when disabled or without Full Access")
        XCTAssertNil(machine.lastObservedChangeCount)

        // First observation with Full Access and strings advances changeCount and allows 1 read.
        XCTAssertTrue(machine.shouldReadPasteboard(changeCount: 5, hasFullAccess: true, hasStrings: checkHasStrings(true), isEnabled: true))
        XCTAssertEqual(hasStringsEvaluations, 1)
        XCTAssertEqual(machine.lastObservedChangeCount, 5)

        // Same or older changeCount MUST NOT trigger another pasteboard read or hasStrings IPC.
        XCTAssertFalse(machine.shouldReadPasteboard(changeCount: 5, hasFullAccess: true, hasStrings: checkHasStrings(true), isEnabled: true))
        XCTAssertFalse(machine.shouldReadPasteboard(changeCount: 4, hasFullAccess: true, hasStrings: checkHasStrings(true), isEnabled: true))
        XCTAssertEqual(hasStringsEvaluations, 1, "hasStrings must short-circuit on unchanged changeCount")

        // Presenting and consuming immediately wipes in-memory state.
        let presented = machine.present(rawClipboardText: "839201", now: 100.0)
        XCTAssertEqual(presented?.insertText, "839201")
        XCTAssertNotNil(machine.activeItem)

        let pasted = machine.consumeForPaste()
        XCTAssertEqual(pasted, "839201")
        XCTAssertNil(machine.activeItem, "Clipboard text must be wiped immediately after paste")
        XCTAssertNil(machine.consumeForPaste(), "Second paste must yield nil")

        // New changeCount without strings records changeCount without reading.
        XCTAssertFalse(machine.shouldReadPasteboard(changeCount: 6, hasFullAccess: true, hasStrings: false, isEnabled: true))
        XCTAssertEqual(machine.lastObservedChangeCount, 6)

        // Subsequent changeCount with strings allows reading and auto-dismiss wipes after 14s.
        XCTAssertTrue(machine.shouldReadPasteboard(changeCount: 7, hasFullAccess: true, hasStrings: true, isEnabled: true))
        XCTAssertNotNil(machine.present(rawClipboardText: "https://apple.com", now: 200.0))
        XCTAssertFalse(machine.checkAutoDismiss(now: 213.9))
        XCTAssertNotNil(machine.activeItem)
        XCTAssertTrue(machine.checkAutoDismiss(now: 214.0))
        XCTAssertNil(machine.activeItem, "Auto-dismiss must wipe in-memory clipboard state")
    }

    func testUserDataFolderSynchronizerBidirectionalShardsAndCustomWordsLWW() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("windwhisper-ios-sync-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        let remoteDir = root.appendingPathComponent("remote", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)

        try "fullPinyin\td\t电\t3\t1000\n"
            .write(to: localDir.appendingPathComponent("user_frequency.ios-1111.tsv"), atomically: true, encoding: .utf8)
        try "fullPinyin\td\t地\t4\t1200\n"
            .write(to: remoteDir.appendingPathComponent("user_frequency.macos-2222.tsv"), atomically: true, encoding: .utf8)
        try "ignored lock"
            .write(to: remoteDir.appendingPathComponent("user_frequency.macos-2222.lock"), atomically: true, encoding: .utf8)

        try "本地新词\tbdxc\t\t2000\t0\n旧词\tjc\t\t1000\t0\n"
            .write(to: localDir.appendingPathComponent("custom_words.tsv"), atomically: true, encoding: .utf8)
        try "旧词\tjc\t\t1500\t1\n远程词\tycc\t3500000\t1800\t0\n"
            .write(to: remoteDir.appendingPathComponent("custom_words.tsv"), atomically: true, encoding: .utf8)
        try "本地新词\tbdxc\t\t1200\t1\n"
            .write(to: remoteDir.appendingPathComponent("custom_words 2.tsv"), atomically: true, encoding: .utf8)

        let report = try UserDataFolderSynchronizer.synchronize(
            localUserData: localDir,
            remoteFolder: remoteDir,
            localDeviceId: "ios-1111",
            now: 2500
        )

        XCTAssertTrue(report.pushedLocalShard)
        XCTAssertEqual(report.pulledRemoteShards, 1)
        XCTAssertTrue(report.mergedCustomWords)
        XCTAssertTrue(FileManager.default.fileExists(atPath: remoteDir.appendingPathComponent("user_frequency.ios-1111.tsv").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: localDir.appendingPathComponent("user_frequency.macos-2222.tsv").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: localDir.appendingPathComponent("user_frequency.macos-2222.lock").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteDir.appendingPathComponent("custom_words 2.tsv").path))

        let localCustom = try String(contentsOf: localDir.appendingPathComponent("custom_words.tsv"), encoding: .utf8)
        let remoteCustom = try String(contentsOf: remoteDir.appendingPathComponent("custom_words.tsv"), encoding: .utf8)
        XCTAssertEqual(localCustom, remoteCustom)
        XCTAssertTrue(localCustom.contains("本地新词\tbdxc\t\t2000\t0"))
        XCTAssertTrue(localCustom.contains("远程词\tycc\t3500000\t1800\t0"))
        XCTAssertTrue(localCustom.contains("旧词\tjc\t\t1500\t1"))
    }

    // MARK: - Smart Input Routing & Direct Transforms

    func testSmartInputRoutesChineseSemicolonAndEqualsWithLayoutSwitch() {
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "；",
                usesChineseSymbols: true,
                hasActiveComposition: false,
                activeComposition: "",
                isSymbolsLayout: false
            ),
            .keyCode(0x3B, switchToLayout: .letters)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "=",
                usesChineseSymbols: true,
                hasActiveComposition: false,
                activeComposition: "",
                isSymbolsLayout: true
            ),
            .keyCode(0x3D, switchToLayout: .numbers)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "=",
                usesChineseSymbols: false,
                hasActiveComposition: false,
                activeComposition: "",
                isSymbolsLayout: true
            ),
            .none
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: ";",
                usesChineseSymbols: false,
                hasActiveComposition: false,
                activeComposition: "",
                isSymbolsLayout: false
            ),
            .none
        )
    }

    func testSmartInputRoutesCalculatorAndCompositionChinesePunctuation() {
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "。",
                usesChineseSymbols: true,
                hasActiveComposition: true,
                activeComposition: "=3",
                isSymbolsLayout: false
            ),
            .keyCode(0x2E, switchToLayout: nil)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "（",
                usesChineseSymbols: true,
                hasActiveComposition: true,
                activeComposition: "=3*",
                isSymbolsLayout: false
            ),
            .keyCode(0x28, switchToLayout: nil)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "）",
                usesChineseSymbols: true,
                hasActiveComposition: true,
                activeComposition: "=3*(1+2",
                isSymbolsLayout: false
            ),
            .keyCode(0x29, switchToLayout: nil)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "（",
                usesChineseSymbols: true,
                hasActiveComposition: true,
                activeComposition: "ni",
                isSymbolsLayout: false
            ),
            .keyCode(0x28, switchToLayout: nil)
        )
        XCTAssertEqual(
            KeyboardSmartInput.routeToEngine(
                keyTitle: "《",
                usesChineseSymbols: true,
                hasActiveComposition: true,
                activeComposition: "ni",
                isSymbolsLayout: true
            ),
            .keyCode(0x3C, switchToLayout: nil)
        )
    }

    func testSmartHalfWidthPunctuationAfterDigitsAndAutoPair() {
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "。",
                contextBeforeInput: "3",
                usesChineseSymbols: true,
                autoPairPunctuation: false
            ),
            .init(text: ".", cursorBack: 0)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "：",
                contextBeforeInput: "12",
                usesChineseSymbols: true,
                autoPairPunctuation: false
            ),
            .init(text: ":", cursorBack: 0)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "。",
                contextBeforeInput: "你好",
                usesChineseSymbols: true,
                autoPairPunctuation: false
            ),
            .init(text: "。", cursorBack: 0)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "。",
                contextBeforeInput: "3.",
                usesChineseSymbols: true,
                autoPairPunctuation: false
            ),
            .init(text: "。", cursorBack: 0)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "（",
                contextBeforeInput: "你好",
                usesChineseSymbols: true,
                autoPairPunctuation: false
            ),
            .init(text: "（", cursorBack: 0)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "（",
                contextBeforeInput: "你好",
                usesChineseSymbols: true,
                autoPairPunctuation: true
            ),
            .init(text: "（）", cursorBack: 1)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "“”",
                contextBeforeInput: "",
                usesChineseSymbols: true,
                autoPairPunctuation: true
            ),
            .init(text: "“”", cursorBack: 1)
        )
        XCTAssertEqual(
            KeyboardSmartInput.transformDirectInput(
                rawText: "(",
                contextBeforeInput: "fn",
                usesChineseSymbols: false,
                autoPairPunctuation: true
            ),
            .init(text: "()", cursorBack: 1)
        )
    }

    // MARK: - Key Sound Preference & Native Sound IDs

    func testKeyboardKeySoundRawIDsMatchNativeIOSCategories() {
        XCTAssertEqual(KeyboardKeySound.input.rawValue, 1123)
        XCTAssertEqual(KeyboardKeySound.delete.rawValue, 1155)
        XCTAssertEqual(KeyboardKeySound.modifier.rawValue, 1156)
    }

    func testKeySoundEnabledPreferenceDefaultsAndOverrides() {
        XCTAssertTrue(KeyboardSharedPreferences.keySoundEnabled(in: nil))

        let suiteName = "com.shendongchun.windwhisper.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(KeyboardSharedPreferences.keySoundEnabled(in: defaults))

        defaults.set(false, forKey: KeyboardSharedPreferences.keySoundEnabledKey)
        XCTAssertFalse(KeyboardSharedPreferences.keySoundEnabled(in: defaults))

        defaults.set(true, forKey: KeyboardSharedPreferences.keySoundEnabledKey)
        XCTAssertTrue(KeyboardSharedPreferences.keySoundEnabled(in: defaults))
    }
}

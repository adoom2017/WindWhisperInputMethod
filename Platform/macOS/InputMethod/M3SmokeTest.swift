import AppKit
import Carbon
import Foundation

enum M3SmokeTest {
    static func run() -> Int32 {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("windwhisper-M3-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        do {
            try verifyKeyMapping()
            print("keyMapping=passed")
            try verifyShiftedPunctuation(root: temporaryRoot)
            print("shiftedPunctuation=passed")
            try verifyPunctuationRules(root: temporaryRoot)
            print("punctuationRules=passed")
            try verifyPassThroughDigitHostText(root: temporaryRoot)
            print("passThroughDigitHostText=passed")
            try verifyAutoPairAndCaretRewind(root: temporaryRoot)
            print("autoPairAndCaretRewind=passed")
            try verifyShortcutMapping()
            print("shortcutMapping=passed")
            try verifyModifierMapping()
            print("modifierMapping=passed")
            try verifyInputModeIndicatorTransition()
            print("inputModeIndicatorTransition=passed")
            try verifyCompositionEditing(root: temporaryRoot)
            print("compositionEditing=passed")
            try verifyShiftModeSwitch(root: temporaryRoot)
            print("shiftModeSwitch=passed")
            try verifyShiftedEnglish(root: temporaryRoot)
            print("shiftedEnglish=passed")
            try verifyShortcutRouting(root: temporaryRoot)
            print("shortcutRouting=passed")
            try verifyFrontendCommit(root: temporaryRoot)
            print("frontendCommit=passed")
            try verifyInputClientFlow(root: temporaryRoot.appendingPathComponent("client", isDirectory: true))
            print("inputClientFlow=passed")
            return EXIT_SUCCESS
        } catch {
            fputs("M3 smoke test failed: \(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    private static func verifyKeyMapping() throws {
        let letter = try requireEvent(character: "n", keyCode: UInt16(kVK_ANSI_N))
        guard KeyMapper.map(letter) == MappedKey(keyCode: 0x6E, modifierMask: 0) else {
            throw InputEngineError.smokeAssertion("ASCII letter mapping is incorrect.")
        }

        let backspace = try requireEvent(character: "\u{7F}", keyCode: UInt16(kVK_Delete))
        guard KeyMapper.map(backspace)?.keyCode == 0xFF08 else {
            throw InputEngineError.smokeAssertion("Backspace mapping is incorrect.")
        }

        let exclamation = try requireEvent(
            character: "!",
            charactersIgnoringModifiers: "1",
            keyCode: UInt16(kVK_ANSI_1),
            flags: .shift
        )
        guard KeyMapper.map(exclamation) == MappedKey(
            keyCode: 0x21,
            modifierMask: KeyMapper.ModifierMask.shift
        ) else {
            throw InputEngineError.smokeAssertion("Shifted punctuation mapping is incorrect.")
        }

        let minus = try requireEvent(character: "-", keyCode: UInt16(kVK_ANSI_Minus))
        let equal = try requireEvent(character: "=", keyCode: UInt16(kVK_ANSI_Equal))
        let tilde = try requireEvent(
            character: "~",
            charactersIgnoringModifiers: "`",
            keyCode: UInt16(kVK_ANSI_Grave),
            flags: .shift
        )
        guard KeyMapper.map(minus) == MappedKey(keyCode: 0x2D, modifierMask: 0),
            KeyMapper.map(equal) == MappedKey(keyCode: 0x3D, modifierMask: 0),
            KeyMapper.map(tilde) == MappedKey(
                keyCode: 0x7E,
                modifierMask: KeyMapper.ModifierMask.shift
            )
        else {
            throw InputEngineError.smokeAssertion("Candidate paging/reverse lookup mapping is incorrect.")
        }
    }

    private static func verifyShiftedPunctuation(root: URL) throws {
        let session = try makeSession(
            root: root.appendingPathComponent("shifted-punctuation", isDirectory: true)
        )
        let event = try requireEvent(
            character: "!",
            charactersIgnoringModifiers: "1",
            keyCode: UInt16(kVK_ANSI_1),
            flags: .shift
        )
        guard let mapped = KeyMapper.map(event),
            session.process(keyCode: mapped.keyCode, modifierMask: mapped.modifierMask),
            try session.readSnapshot().commitText == "！"
        else {
            throw InputEngineError.smokeAssertion(
                "Shift+1 did not commit the Chinese exclamation mark."
            )
        }
    }

    private static func verifyPunctuationRules(root: URL) throws {
        let session = try makeSession(
            root: root.appendingPathComponent("punctuation-rules", isDirectory: true)
        )
        func commit(_ character: Character) throws -> String? {
            let keyCode = Int32(character.unicodeScalars.first!.value)
            guard session.process(keyCode: keyCode) else { return nil }
            return try session.readSnapshot().commitText
        }
        let expectations: [(Character, String?)] = [
            (",", "，"), ("\\", "、"), ("^", "……"), ("_", "——"), ("<", "《"),
            ("\"", "\u{201C}"), ("\"", "\u{201D}"),
            ("@", nil), ("#", nil), ("/", nil), ("$", nil), ("%", nil),
            ("3", nil), (".", "."), (".", "。"),
            ("1", nil), (":", ":"), (":", "："),
        ]
        for (character, expected) in expectations {
            guard try commit(character) == expected else {
                throw InputEngineError.smokeAssertion(
                    "Chinese-mode punctuation for \(character) is incorrect."
                )
            }
        }
        guard session.simulate(sequence: "ni"), try commit("@")?.hasSuffix("@") == true else {
            throw InputEngineError.smokeAssertion("@ after a composition was not kept half-width.")
        }
        guard session.setOption("punct_underscore", enabled: false),
            session.setOption("punct_yuan", enabled: true),
            try commit("_") == nil, try commit("$") == "￥", try commit("[") == "【"
        else {
            throw InputEngineError.smokeAssertion("Per-key punctuation options were not applied.")
        }
    }

    private static func verifyPassThroughDigitHostText(root: URL) throws {
        let session = try makeSession(
            root: root.appendingPathComponent("host-digits", isDirectory: true)
        )
        let digit3 = MappedKey(keyCode: 0x33, modifierMask: 0)
        guard !session.process(keyCode: digit3.keyCode, modifierMask: digit3.modifierMask) else {
            throw InputEngineError.smokeAssertion("Idle digit should pass through to host app.")
        }
        WindWhisperInputController.notePassThroughKey(digit3, in: session)
        guard session.process(keyCode: 0x2E), try session.readSnapshot().commitText == "." else {
            throw InputEngineError.smokeAssertion("Period after pass-through digit did not commit half-width '.'.")
        }

        // Simulate host-inserted digit (e.g. from external paste/app) via noteHostText directly.
        session.noteHostText("12")
        guard session.process(keyCode: 0x3A, modifierMask: KeyMapper.ModifierMask.shift),
            try session.readSnapshot().commitText == ":"
        else {
            throw InputEngineError.smokeAssertion("Colon after host digit did not commit half-width ':'.")
        }

        // Non-digit navigation pass-through clears digit context so next '.' becomes '。'.
        session.noteHostText("9")
        WindWhisperInputController.notePassThroughKey(MappedKey(keyCode: 0xFF51, modifierMask: 0), in: session)
        guard session.process(keyCode: 0x2E), try session.readSnapshot().commitText == "。" else {
            throw InputEngineError.smokeAssertion("Navigation pass-through did not clear digit context.")
        }
    }

    private static func verifyAutoPairAndCaretRewind(root: URL) throws {
        let session = try makeSession(
            root: root.appendingPathComponent("auto-pair", isDirectory: true)
        )
        // Default OFF: double quote commits single opening quote with 0 rewind.
        guard session.option("auto_pair_punct") == false,
            session.process(keyCode: 0x22, modifierMask: KeyMapper.ModifierMask.shift)
        else {
            throw InputEngineError.smokeAssertion("Default auto_pair_punct state or quote handling failed.")
        }
        let defaultSnapshot = try session.readSnapshot()
        guard defaultSnapshot.commitText == "\u{201C}", defaultSnapshot.commitCursorBack == 0 else {
            throw InputEngineError.smokeAssertion("Auto-pair unexpectedly activated when disabled.")
        }

        // Turn ON auto_pair_punct and test IMK client caret rewind.
        guard session.setOption("auto_pair_punct", enabled: true) else {
            throw InputEngineError.smokeAssertion("Could not enable auto_pair_punct option.")
        }
        let client = M3InputClientDouble()
        var hasMarkedText = false
        guard session.process(keyCode: 0x22, modifierMask: KeyMapper.ModifierMask.shift) else {
            throw InputEngineError.smokeAssertion("Double quote was not consumed with auto_pair_punct ON.")
        }
        let pairedSnapshot = try session.readSnapshot()
        guard pairedSnapshot.commitText == "“”", pairedSnapshot.commitCursorBack == 1 else {
            throw InputEngineError.smokeAssertion("Paired quote snapshot did not request 1 UTF-16 caret rewind.")
        }
        hasMarkedText = ClientUpdater.apply(pairedSnapshot, to: client, hadMarkedText: hasMarkedText)
        guard client.committedText == "“”", client.selectedRange() == NSRange(location: 1, length: 0) else {
            throw InputEngineError.smokeAssertion("ClientUpdater did not rewind IMK caret between paired quotes.")
        }

        // Typing inside the paired quotes should insert between “ and ”.
        client.insertText("风语", replacementRange: NSRange(location: NSNotFound, length: NSNotFound))
        guard client.committedText == "“风语”" else {
            throw InputEngineError.smokeAssertion("Text inserted after caret rewind did not land inside paired quotes.")
        }

        // Verify safe fallback when host client reports NSNotFound or underflow selectedRange.
        let terminalLikeClient = M3InputClientDouble()
        terminalLikeClient.selectedRangeOverride = NSRange(location: NSNotFound, length: 0)
        guard session.process(keyCode: 0x28, modifierMask: KeyMapper.ModifierMask.shift) else {
            throw InputEngineError.smokeAssertion("Left parenthesis was not consumed with auto_pair_punct ON.")
        }
        let parenSnapshot = try session.readSnapshot()
        guard parenSnapshot.commitText == "（）", parenSnapshot.commitCursorBack == 1 else {
            throw InputEngineError.smokeAssertion("Paired parentheses snapshot was incorrect.")
        }
        _ = ClientUpdater.apply(parenSnapshot, to: terminalLikeClient, hadMarkedText: false)
        guard terminalLikeClient.committedText == "（）", terminalLikeClient.setMarkedTextCallCount == 0 else {
            throw InputEngineError.smokeAssertion("ClientUpdater did not safely skip rewind when selectedRange is NSNotFound.")
        }

        let zeroRangeClient = M3InputClientDouble()
        zeroRangeClient.selectedRangeOverride = NSRange(location: 0, length: 0)
        guard !ClientUpdater.rewindCaret(by: 1, committedText: "（）", in: zeroRangeClient),
            zeroRangeClient.setMarkedTextCallCount == 0
        else {
            throw InputEngineError.smokeAssertion("ClientUpdater did not guard against caret underflow.")
        }
    }

    private static func verifyShortcutMapping() throws {
        let command = try requireEvent(
            character: "n",
            keyCode: UInt16(kVK_ANSI_N),
            flags: .command
        )
        guard KeyMapper.map(command) == nil else {
            throw InputEngineError.smokeAssertion("A Command shortcut was not passed through.")
        }

        let control = try requireEvent(
            character: "j",
            keyCode: UInt16(kVK_ANSI_J),
            flags: .control
        )
        guard KeyMapper.map(control)?.modifierMask == KeyMapper.ModifierMask.control else {
            throw InputEngineError.smokeAssertion("A Control shortcut was not routed to the input engine.")
        }

        let option = try requireEvent(
            character: "n",
            keyCode: UInt16(kVK_ANSI_N),
            flags: .option
        )
        guard KeyMapper.map(option)?.modifierMask == KeyMapper.ModifierMask.option else {
            throw InputEngineError.smokeAssertion("An Option key was not offered to the input engine.")
        }
    }

    private static func verifyModifierMapping() throws {
        let press = KeyMapper.mapModifierChange(
            keyCode: UInt16(kVK_Shift),
            modifierFlags: .shift,
            changedFlags: .shift
        )
        let release = KeyMapper.mapModifierChange(
            keyCode: 0,
            modifierFlags: [],
            changedFlags: .shift
        )
        guard press == MappedKey(
            keyCode: 0xFFE1,
            modifierMask: KeyMapper.ModifierMask.shift
        ), release == MappedKey(
            keyCode: 0xFFE1,
            modifierMask: KeyMapper.ModifierMask.release
        )
        else {
            throw InputEngineError.smokeAssertion("Shift press/release mapping is incorrect.")
        }
    }

    private static func verifyInputModeIndicatorTransition() throws {
        guard InputModeIndicatorTransition.state(before: false, after: true) == .english,
            InputModeIndicatorTransition.state(before: true, after: false) == .chinese,
            InputModeIndicatorTransition.state(before: false, after: false) == nil,
            InputModeIndicatorState.chinese.displayText == "中",
            InputModeIndicatorState.english.displayText == "英",
            InputModeIndicatorState.chinese.accessibilityText == "中文",
            InputModeIndicatorState.english.accessibilityText == "英文"
        else {
            throw InputEngineError.smokeAssertion("Input mode indicator transition is incorrect.")
        }
    }

    private static func verifyCompositionEditing(root: URL) throws {
        let session = try makeSession(root: root.appendingPathComponent("editing", isDirectory: true))
        try process(character: "n", keyCode: UInt16(kVK_ANSI_N), in: session)
        try process(character: "i", keyCode: UInt16(kVK_ANSI_I), in: session)
        guard try session.readSnapshot().composition?.text == "ni" else {
            throw InputEngineError.smokeAssertion("The expected marked text was not created.")
        }

        try process(character: "\u{7F}", keyCode: UInt16(kVK_Delete), in: session)
        guard try session.readSnapshot().composition?.text == "n" else {
            throw InputEngineError.smokeAssertion("Backspace did not edit the composition.")
        }

        try process(character: "\u{1B}", keyCode: UInt16(kVK_Escape), in: session)
        guard try session.readSnapshot().composition == nil else {
            throw InputEngineError.smokeAssertion("Escape did not clear the composition.")
        }
    }

    private static func verifyShiftModeSwitch(root: URL) throws {
        let session = try makeSession(root: root.appendingPathComponent("shift", isDirectory: true))
        guard session.option("ascii_mode") == false else {
            throw InputEngineError.smokeAssertion("The session did not start in Chinese mode.")
        }
        guard session.simulate(sequence: "ni") else {
            throw InputEngineError.smokeAssertion("Could not prepare a composition for Shift.")
        }
        try tapModifier(UInt16(kVK_Shift), flag: .shift, in: session)
        let switched = try session.readSnapshot()
        guard switched.status.isASCIIMode, switched.commitText == "ni",
            switched.composition == nil
        else {
            throw InputEngineError.smokeAssertion("Shift did not commit the code and enter English mode.")
        }
        guard !session.process(keyCode: 0x61) else {
            throw InputEngineError.smokeAssertion("English mode did not pass a letter through to macOS.")
        }
        let english = try session.readSnapshot()
        guard english.commitText == nil, english.composition == nil else {
            throw InputEngineError.smokeAssertion("English mode unexpectedly composed ASCII text.")
        }
        try tapModifier(UInt16(kVK_Shift), flag: .shift, in: session)
        let restored = try session.readSnapshot()
        guard !restored.status.isASCIIMode, restored.commitText == nil else {
            throw InputEngineError.smokeAssertion("A second Shift tap did not restore Chinese mode.")
        }

        try tapModifier(UInt16(kVK_RightShift), flag: .shift, in: session)
        guard try session.readSnapshot().status.isASCIIMode == false else {
            throw InputEngineError.smokeAssertion("Right Shift should be a no-op in the native key mapping.")
        }
    }

    private static func verifyShiftedEnglish(root: URL) throws {
        let session = try makeSession(root: root.appendingPathComponent("shifted-english", isDirectory: true))
        let shiftedA = try requireEvent(
            character: "A",
            keyCode: UInt16(kVK_ANSI_A),
            flags: .shift
        )
        guard let mapped = KeyMapper.map(shiftedA),
              mapped.modifierMask & KeyMapper.ModifierMask.shift != 0,
              session.process(keyCode: mapped.keyCode, modifierMask: mapped.modifierMask),
              try session.readSnapshot().commitText == "A"
        else {
            throw InputEngineError.smokeAssertion("Shift+letter did not commit uppercase English in Chinese mode.")
        }

    }

    private static func verifyShortcutRouting(root: URL) throws {
        let session = try makeSession(
            root: root.appendingPathComponent("shortcuts", isDirectory: true),
            schemaIdentifier: FengYuSchema.flypy.rawValue
        )
        let punctuationBefore = session.option("ascii_punct")
        try routeShortcut(
            character: ".",
            keyCode: UInt16(kVK_ANSI_Period),
            flags: .control,
            in: session
        )
        guard let punctuationBefore,
            session.option("ascii_punct") == !punctuationBefore
        else {
            throw InputEngineError.smokeAssertion("Control+. did not toggle Chinese/English punctuation.")
        }

        let simplificationBefore = session.option("simplification")
        try routeShortcut(
            character: "j",
            keyCode: UInt16(kVK_ANSI_J),
            flags: .control,
            in: session
        )
        guard let simplificationBefore,
            session.option("simplification") == !simplificationBefore
        else {
            throw InputEngineError.smokeAssertion("Control+j did not toggle character conversion.")
        }

        let fullShapeBefore = session.option("full_shape")
        try routeShortcut(character: " ", keyCode: UInt16(kVK_Space), flags: .shift, in: session)
        guard let fullShapeBefore,
            session.option("full_shape") == !fullShapeBefore
        else {
            throw InputEngineError.smokeAssertion("Shift+Space did not toggle full-width mode.")
        }
    }

    private static func verifyFrontendCommit(root: URL) throws {
        let session = try makeSession(root: root.appendingPathComponent("commit", isDirectory: true))
        for (character, keyCode) in [
            ("n", UInt16(kVK_ANSI_N)),
            ("i", UInt16(kVK_ANSI_I)),
            ("h", UInt16(kVK_ANSI_H)),
            ("a", UInt16(kVK_ANSI_A)),
            ("o", UInt16(kVK_ANSI_O)),
            (" ", UInt16(kVK_Space)),
        ] {
            try process(character: character, keyCode: keyCode, in: session)
        }
        guard try session.readSnapshot().commitText == "你好" else {
            throw InputEngineError.smokeAssertion("The frontend sequence did not commit the expected text.")
        }
    }

    private static func verifyInputClientFlow(root: URL) throws {
        let client = M3InputClientDouble()
        let session = try makeSession(root: root)
        var hasMarkedText = false

        func processAndPublish(_ character: String, keyCode: UInt16) throws {
            try process(character: character, keyCode: keyCode, in: session)
            hasMarkedText = ClientUpdater.apply(
                try session.readSnapshot(),
                to: client,
                hadMarkedText: hasMarkedText
            )
        }

        for (character, keyCode) in [
            ("n", UInt16(kVK_ANSI_N)),
            ("i", UInt16(kVK_ANSI_I)),
        ] {
            try processAndPublish(character, keyCode: keyCode)
        }
        guard client.markedText == "ni" else {
            throw InputEngineError.smokeAssertion("The frontend did not publish marked text.")
        }

        try processAndPublish("\u{7F}", keyCode: UInt16(kVK_Delete))
        guard client.markedText == "n" else {
            throw InputEngineError.smokeAssertion("The frontend did not update marked text after Backspace.")
        }

        try processAndPublish("\u{1B}", keyCode: UInt16(kVK_Escape))
        guard client.markedText.isEmpty else {
            throw InputEngineError.smokeAssertion("The frontend did not clear marked text after Escape.")
        }

        for (character, keyCode) in [
            ("n", UInt16(kVK_ANSI_N)),
            ("i", UInt16(kVK_ANSI_I)),
            ("h", UInt16(kVK_ANSI_H)),
            ("a", UInt16(kVK_ANSI_A)),
            ("o", UInt16(kVK_ANSI_O)),
            (" ", UInt16(kVK_Space)),
        ] {
            try processAndPublish(character, keyCode: keyCode)
        }
        guard client.committedText == "你好", client.markedText.isEmpty else {
            throw InputEngineError.smokeAssertion("The frontend did not commit text to its IMK client.")
        }
    }

    private static func makeSession(
        root: URL,
        schemaIdentifier: String = FengYuSchema.fullPinyin.rawValue
    ) throws -> InputSession {
        let paths = try InputServicePaths.applicationDefaults()
        let service = try InputService(paths: .temporary(root: root, sharedData: paths.sharedData))
        let session = try service.makeSession()
        guard session.selectSchema(identifier: schemaIdentifier) else {
            throw InputEngineError.smokeAssertion("M3 could not select schema \(schemaIdentifier)")
        }
        return session
    }

    private static func process(
        character: String,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags = [],
        in session: InputSession
    ) throws {
        let event = try requireEvent(character: character, keyCode: keyCode, flags: flags)
        guard let mapped = KeyMapper.map(event) else {
            throw InputEngineError.smokeAssertion("A test key could not be mapped.")
        }
        guard session.process(keyCode: mapped.keyCode, modifierMask: mapped.modifierMask) else {
            throw InputEngineError.smokeAssertion("input-engine rejected a mapped test key.")
        }
    }

    private static func tapModifier(
        _ keyCode: UInt16,
        flag: NSEvent.ModifierFlags,
        in session: InputSession
    ) throws {
        guard let press = KeyMapper.mapModifierChange(
            keyCode: keyCode,
            modifierFlags: flag,
            changedFlags: flag
        ), let release = KeyMapper.mapModifierChange(
            keyCode: keyCode,
            modifierFlags: [],
            changedFlags: flag
        ) else {
            throw InputEngineError.smokeAssertion("A modifier event could not be mapped.")
        }
        _ = session.process(keyCode: press.keyCode, modifierMask: press.modifierMask)
        _ = session.process(keyCode: release.keyCode, modifierMask: release.modifierMask)
    }

    private static func routeShortcut(
        character: String,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        in session: InputSession
    ) throws {
        let event = try requireEvent(character: character, keyCode: keyCode, flags: flags)
        guard let mapped = KeyMapper.map(event) else {
            throw InputEngineError.smokeAssertion("An input-engine shortcut could not be mapped.")
        }
        _ = session.process(keyCode: mapped.keyCode, modifierMask: mapped.modifierMask)
    }

    private static func requireEvent(
        character: String,
        charactersIgnoringModifiers: String? = nil,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: charactersIgnoringModifiers ?? character,
                isARepeat: false,
                keyCode: keyCode
            )
        else {
            throw InputEngineError.smokeAssertion("A synthetic key event could not be created.")
        }
        return event
    }
}

final class M3InputClientDouble: NSObject, IMKTextInput {
    private(set) var committedText = ""
    private(set) var markedText = ""
    private(set) var caretLocation = 0
    private(set) var setMarkedTextCallCount = 0
    var selectedRangeOverride: NSRange?
    var bundleIdentifierValue = "com.shendongchun.inputmethod.windwhisper.m3-smoke"
    var lineHeightRectangle = NSRect.zero
    var firstRectResult = NSRect.zero

    func insertText(_ string: Any!, replacementRange: NSRange) {
        let insertion = text(from: string)
        let utf16 = committedText.utf16
        let clampedLocation = min(max(caretLocation, 0), utf16.count)
        let insertionIndex = utf16.index(utf16.startIndex, offsetBy: clampedLocation)
        let prefix = String(committedText[..<insertionIndex])
        let suffix = String(committedText[insertionIndex...])
        committedText = prefix + insertion + suffix
        caretLocation = clampedLocation + insertion.utf16.count
        markedText = ""
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        setMarkedTextCallCount += 1
        let value = text(from: string)
        markedText = value
        if value.isEmpty,
            replacementRange.location != NSNotFound,
            replacementRange.length == 0,
            replacementRange.location <= committedText.utf16.count
        {
            caretLocation = replacementRange.location
        }
    }

    func selectedRange() -> NSRange {
        if let selectedRangeOverride {
            return selectedRangeOverride
        }
        return NSRange(location: caretLocation, length: 0)
    }

    func markedRange() -> NSRange {
        guard !markedText.isEmpty else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: committedText.utf16.count, length: markedText.utf16.count)
    }

    func attributedSubstring(from range: NSRange) -> NSAttributedString! {
        NSAttributedString(string: substring(in: range))
    }

    func length() -> Int {
        (committedText + markedText).utf16.count
    }

    func characterIndex(
        for point: NSPoint,
        tracking mappingMode: IMKLocationToOffsetMappingMode,
        inMarkedRange: UnsafeMutablePointer<ObjCBool>!
    ) -> Int {
        inMarkedRange?.pointee = false
        return 0
    }

    func attributes(
        forCharacterIndex index: Int,
        lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!
    ) -> [AnyHashable: Any]! {
        lineRect?.pointee = lineHeightRectangle
        return [:]
    }

    func validAttributesForMarkedText() -> [Any]! {
        []
    }

    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}

    func selectMode(_ modeIdentifier: String!) {}

    func supportsUnicode() -> Bool {
        true
    }

    func bundleIdentifier() -> String! {
        bundleIdentifierValue
    }

    func windowLevel() -> CGWindowLevel {
        CGWindowLevelForKey(.normalWindow)
    }

    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool {
        false
    }

    func uniqueClientIdentifierString() -> String! {
        "windwhisper-M3-Smoke"
    }

    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! {
        actualRange?.pointee = range
        return substring(in: range)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer!) -> NSRect {
        actualRange?.pointee = range
        return firstRectResult
    }

    private func text(from value: Any?) -> String {
        if let attributedString = value as? NSAttributedString {
            return attributedString.string
        }
        return value as? String ?? ""
    }

    private func substring(in range: NSRange) -> String {
        let text = committedText + markedText
        guard
            range.location != NSNotFound,
            range.location <= text.utf16.count,
            NSMaxRange(range) <= text.utf16.count,
            let swiftRange = Range(range, in: text)
        else {
            return ""
        }
        return String(text[swiftRange])
    }
}

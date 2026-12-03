import Foundation

private func fail(_ message: String, line: Int = #line) -> Never {
    fputs("FAIL (line \(line)): \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        fail(message, line: line)
    }
}

private func keyCode(of character: Character) -> Int32 {
    Int32(character.asciiValue!)
}

private func expectCommit(
    _ session: InputSession,
    key: Character,
    expected: String,
    cursorBack: Int = 0,
    modifiers: Int32 = 0,
    line: Int = #line
) throws {
    let handled = session.process(keyCode: keyCode(of: key), modifierMask: modifiers)
    check(handled, "expected key '\(key)' to be handled", line: line)
    let snapshot = try session.readSnapshot()
    check(
        snapshot.commitText == expected,
        "expected commit '\(expected)', got '\(snapshot.commitText ?? "<nil>")'",
        line: line
    )
    check(
        snapshot.commitCursorBack == cursorBack,
        "expected commitCursorBack \(cursorBack), got \(snapshot.commitCursorBack)",
        line: line
    )
    // One-shot delivery: subsequent snapshot clears commit and commitCursorBack.
    let second = try session.readSnapshot()
    check(second.commitText == nil, "expected second snapshot commitText nil", line: line)
    check(second.commitCursorBack == 0, "expected second snapshot commitCursorBack 0", line: line)
}

@main
enum PunctuationSwiftTests {
    static func main() {
        do {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("windwhisper-punct-swift-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let shared = root.appendingPathComponent("Shared", isDirectory: true)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let dict = """
    你好\tnihao\t1000000\tpinyin\t0
    你\tni\t2000000\tpinyin\t1
    你\tni\t2000000\tflypy\t2
    """
    try dict.write(to: shared.appendingPathComponent("fy.dict.yaml"), atomically: true, encoding: .utf8)

    let service = try InputService(paths: .temporary(root: root, sharedData: shared))
    let session = try service.makeSession()
    check(session.selectSchema(identifier: FengYuSchema.fullPinyin.rawValue), "select fullPinyin")

    // Verify default InputSnapshot init preserves backward compatibility (commitCursorBack defaults to 0).
    let compatSnapshot = InputSnapshot(
        commitText: "测",
        composition: nil,
        menu: MenuSnapshot(
            pageSize: 5,
            pageNumber: 0,
            isLastPage: true,
            highlightedIndex: 0,
            candidates: []
        ),
        status: StatusSnapshot(
            schemaIdentifier: FengYuSchema.fullPinyin.rawValue,
            schemaName: FengYuSchema.fullPinyin.displayName,
            isComposing: false,
            isASCIIMode: false,
            isDisabled: false
        )
    )
    check(compatSnapshot.commitCursorBack == 0, "InputSnapshot default commitCursorBack == 0")

    // -------------------------------------------------------------------------
    // 1. Smart half-width punctuation after digits
    // -------------------------------------------------------------------------
    try expectCommit(session, key: ".", expected: "。")
    try expectCommit(session, key: ":", expected: "：")

    // Direct digit typing: 3.14
    check(!session.process(keyCode: keyCode(of: "3")), "'3' passes through")
    try expectCommit(session, key: ".", expected: ".")
    check(!session.process(keyCode: keyCode(of: "1")), "'1' passes through")
    check(!session.process(keyCode: keyCode(of: "4")), "'4' passes through")
    try expectCommit(session, key: ".", expected: ".")
    try expectCommit(session, key: ".", expected: "。")

    // Direct digit typing: 12:30 including Shift press/release around ':'
    check(!session.process(keyCode: keyCode(of: "1")), "'1' passes through")
    check(!session.process(keyCode: keyCode(of: "2")), "'2' passes through")
    check(!session.process(keyCode: 0xFFE1, modifierMask: 0), "left shift press does not clear digit")
    try expectCommit(session, key: ":", expected: ":", modifiers: InputEngineModifierMask.shift)
    check(
        !session.process(keyCode: 0xFFE1, modifierMask: InputEngineModifierMask.release),
        "left shift release after ':' does not toggle ascii_mode"
    )
    check(session.option("ascii_mode") == false, "still in Chinese mode")
    check(!session.process(keyCode: keyCode(of: "3")), "'3' passes through")
    check(!session.process(keyCode: keyCode(of: "0")), "'0' passes through")
    check(!session.process(keyCode: 0xFFE2, modifierMask: 0), "right shift press does not clear digit")
    try expectCommit(session, key: ":", expected: ":", modifiers: InputEngineModifierMask.shift)
    try expectCommit(session, key: ":", expected: "：", modifiers: InputEngineModifierMask.shift)

    // All digits 0-9
    for digit in "0123456789" {
        check(!session.process(keyCode: keyCode(of: digit)), "digit \(digit) passes through")
        try expectCommit(session, key: ".", expected: ".")
        check(!session.process(keyCode: keyCode(of: digit)), "digit \(digit) passes through")
        try expectCommit(session, key: ":", expected: ":")
    }

    // noteHostText(_:)
    session.noteHostText("3")
    try expectCommit(session, key: ".", expected: ".")
    try expectCommit(session, key: ".", expected: "。")

    session.noteHostText("12")
    try expectCommit(session, key: ":", expected: ":")
    try expectCommit(session, key: ":", expected: "：")

    session.noteHostText("abc9")
    try expectCommit(session, key: ".", expected: ".")

    session.noteHostText("9")
    session.noteHostText("")
    try expectCommit(session, key: ".", expected: "。")

    session.noteHostText("9")
    session.noteHostText("你好")
    try expectCommit(session, key: ":", expected: "：")

    // Candidate selection with digit '1' does not trigger digit context.
    check(session.simulate(sequence: "ni"), "type ni")
    try expectCommit(session, key: "1", expected: "你")
    try expectCommit(session, key: ".", expected: "。")

    // Composing overrides previous host digit context.
    session.noteHostText("5")
    check(session.simulate(sequence: "nihao"), "type nihao")
    try expectCommit(session, key: ".", expected: "你好。")

    // full_shape disables smart half-width punctuation after digits.
    check(session.setOption("full_shape", enabled: true), "enable full_shape")
    session.noteHostText("3")
    try expectCommit(session, key: ".", expected: "。")
    session.noteHostText("2")
    try expectCommit(session, key: ":", expected: "：")
    check(session.setOption("full_shape", enabled: false), "disable full_shape")

    // ascii_punct disables Chinese & smart punctuation.
    check(session.setOption("ascii_punct", enabled: true), "enable ascii_punct")
    session.noteHostText("3")
    check(!session.process(keyCode: keyCode(of: ".")), "ascii_punct passes '.'")
    check(!session.process(keyCode: keyCode(of: ":")), "ascii_punct passes ':'")
    check(session.setOption("ascii_punct", enabled: false), "disable ascii_punct")

    // Clean continuation after 3.14
    check(!session.process(keyCode: keyCode(of: "3")), "'3'")
    try expectCommit(session, key: ".", expected: ".")
    check(!session.process(keyCode: keyCode(of: "1")), "'1'")
    check(!session.process(keyCode: keyCode(of: "4")), "'4'")
    check(session.simulate(sequence: "nihao"), "type nihao")
    try expectCommit(session, key: " ", expected: "你好")

    // -------------------------------------------------------------------------
    // 2. Auto-closing paired symbols (auto_pair_punct)
    // -------------------------------------------------------------------------
    check(session.option("auto_pair_punct") == false, "auto_pair_punct default OFF")

    // Default OFF behavior
    try expectCommit(session, key: "\"", expected: "“", cursorBack: 0)
    try expectCommit(session, key: "\"", expected: "”", cursorBack: 0)
    try expectCommit(session, key: "'", expected: "‘", cursorBack: 0)
    try expectCommit(session, key: "'", expected: "’", cursorBack: 0)
    try expectCommit(session, key: "(", expected: "（", cursorBack: 0)
    try expectCommit(session, key: "[", expected: "【", cursorBack: 0)
    try expectCommit(session, key: "<", expected: "《", cursorBack: 0)

    // Leave open quote state before turning auto_pair_punct ON.
    try expectCommit(session, key: "\"", expected: "“", cursorBack: 0)
    try expectCommit(session, key: "'", expected: "‘", cursorBack: 0)

    check(session.setOption("auto_pair_punct", enabled: true), "enable auto_pair_punct")
    check(session.option("auto_pair_punct") == true, "auto_pair_punct ON")

    try expectCommit(session, key: "\"", expected: "“”", cursorBack: 1)
    try expectCommit(session, key: "\"", expected: "“”", cursorBack: 1)
    try expectCommit(session, key: "'", expected: "‘’", cursorBack: 1)
    try expectCommit(session, key: "'", expected: "‘’", cursorBack: 1)
    try expectCommit(session, key: "(", expected: "（）", cursorBack: 1)
    try expectCommit(session, key: "[", expected: "【】", cursorBack: 1)
    try expectCommit(session, key: "<", expected: "《》", cursorBack: 1)

    // Closing brackets & other punctuation keep cursorBack == 0
    try expectCommit(session, key: ")", expected: "）", cursorBack: 0)
    try expectCommit(session, key: "]", expected: "】", cursorBack: 0)
    try expectCommit(session, key: ">", expected: "》", cursorBack: 0)
    try expectCommit(session, key: ",", expected: "，", cursorBack: 0)

    // punct_bracket / punct_angle OFF keeps existing behavior even with auto_pair_punct ON
    check(session.setOption("punct_bracket", enabled: false), "disable punct_bracket")
    check(session.setOption("punct_angle", enabled: false), "disable punct_angle")
    check(!session.process(keyCode: keyCode(of: "[")), "'[' passes through when punct_bracket OFF")
    check(!session.process(keyCode: keyCode(of: "<")), "'<' passes through when punct_angle OFF")
    check(session.setOption("full_shape", enabled: true), "enable full_shape")
    try expectCommit(session, key: "[", expected: "［", cursorBack: 0)
    try expectCommit(session, key: "<", expected: "＜", cursorBack: 0)
    check(session.setOption("full_shape", enabled: false), "disable full_shape")
    check(session.setOption("punct_bracket", enabled: true), "enable punct_bracket")
    check(session.setOption("punct_angle", enabled: true), "enable punct_angle")

    // Composing + paired punctuation
    check(session.simulate(sequence: "nihao"), "type nihao")
    try expectCommit(session, key: "(", expected: "你好（）", cursorBack: 1)
    check(session.simulate(sequence: "nihao"), "type nihao")
    try expectCommit(session, key: "\"", expected: "你好“”", cursorBack: 1)

    // fullPinyin syllable separator '\'' while composing
    check(session.simulate(sequence: "ni"), "type ni")
    check(session.process(keyCode: keyCode(of: "'")), "' acts as pinyin separator")
    let sepSnap = try session.readSnapshot()
    check(sepSnap.commitText == nil && sepSnap.commitCursorBack == 0, "no commit on pinyin separator")
    check(sepSnap.composition?.text == "ni'", "composition contains separator")
    session.clearComposition()

    // flypy shape composing + '\'' pairs single quotes
    check(session.selectSchema(identifier: FengYuSchema.flypy.rawValue), "select flypy")
    check(session.simulate(sequence: "ni"), "type ni in flypy")
    try expectCommit(session, key: "'", expected: "你‘’", cursorBack: 1)
    check(session.selectSchema(identifier: FengYuSchema.fullPinyin.rawValue), "back to fullPinyin")

    // ascii_punct ON disables auto-pair
    check(session.setOption("ascii_punct", enabled: true), "enable ascii_punct")
    for ch in ["\"", "'", "(", "[", "<"] as [Character] {
        check(!session.process(keyCode: keyCode(of: ch)), "\(ch) passes through in ascii_punct")
        let s = try session.readSnapshot()
        check(s.commitText == nil && s.commitCursorBack == 0, "no commit/cursorBack in ascii_punct")
    }
    check(session.setOption("ascii_punct", enabled: false), "disable ascii_punct")

    // ascii_mode ON disables auto-pair & smart digit punct
    check(session.setOption("ascii_mode", enabled: true), "enable ascii_mode")
    for ch in ["\"", "'", "(", "[", "<", ".", ":"] as [Character] {
        check(!session.process(keyCode: keyCode(of: ch)), "\(ch) passes through in ascii_mode")
        let s = try session.readSnapshot()
        check(s.status.isASCIIMode && s.commitText == nil && s.commitCursorBack == 0, "ascii_mode clean")
    }
    check(session.setOption("ascii_mode", enabled: false), "disable ascii_mode")

    // Turning auto_pair_punct back OFF restores clean alternating quotes
    check(session.setOption("auto_pair_punct", enabled: false), "disable auto_pair_punct")
    try expectCommit(session, key: "\"", expected: "“", cursorBack: 0)
    try expectCommit(session, key: "\"", expected: "”", cursorBack: 0)
    try expectCommit(session, key: "'", expected: "‘", cursorBack: 0)
    try expectCommit(session, key: "'", expected: "’", cursorBack: 0)
    try expectCommit(session, key: "(", expected: "（", cursorBack: 0)
    try expectCommit(session, key: "[", expected: "【", cursorBack: 0)
    try expectCommit(session, key: "<", expected: "《", cursorBack: 0)

    // clearComposition resets pending commitCursorBack
    check(session.setOption("auto_pair_punct", enabled: true), "enable auto_pair_punct")
    check(session.process(keyCode: keyCode(of: "(")), "produce pair")
    session.clearComposition()
    let cleared = try session.readSnapshot()
    check(cleared.commitText == nil && cleared.commitCursorBack == 0, "clearComposition resets cursorBack")

            print("swift punctuation tests passed")
        } catch {
            fail("unexpected error: \(error)")
        }
    }
}

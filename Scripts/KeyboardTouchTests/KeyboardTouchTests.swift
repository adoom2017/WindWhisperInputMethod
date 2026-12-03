import XCTest
import UIKit

final class KeyboardTouchTests: XCTestCase {
    @MainActor
    func testInstalledExtensionBackspaceRepeats() {
        verifyInstalledExtensionBackspaceRepeats(dark: false)
    }

    @MainActor
    func testInstalledExtensionDarkBackspaceRepeats() {
        verifyInstalledExtensionBackspaceRepeats(dark: true)
    }

    @MainActor
    private func verifyInstalledExtensionBackspaceRepeats(dark: Bool) {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-extension-test", "--backspace-test"]
        if dark { app.launchArguments.append("--dark-keyboard") }
        app.launch()
        let field = app.textFields["extensionText"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let delete = app.buttons["删除"]
        XCTAssertTrue(delete.waitForExistence(timeout: 10))
        func textCount() -> Int { (field.value as? String)?.count ?? 0 }
        func assertStopped() {
            let value = field.value as? String ?? ""
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", value), object: field)
            changed.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 0.35), .completed,
                           "Deletion must stop when the finger leaves the key")
        }
        XCTAssertEqual(textCount(), 64)
        delete.tap()
        XCTAssertEqual(textCount(), 63, "A quick tap deletes exactly one character")
        delete.press(forDuration: 0.8)
        let afterHold = textCount()
        XCTAssertLessThanOrEqual(afterHold, 59, "A held key must delete repeatedly")
        XCTAssertGreaterThan(afterHold, 0)
        assertStopped()

        let frame = delete.frame
        let gap = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX - 2, dy: frame.midY))
        gap.press(forDuration: 0.8)
        XCTAssertLessThanOrEqual(textCount(), afterHold - 4, "Repeat also works from the enlarged touch region")
        assertStopped()
        let beforeDrag = textCount()
        gap.press(forDuration: 0.05,
                  thenDragTo: app.buttons["t"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                  withVelocity: .fast, thenHoldForDuration: 2)
        XCTAssertGreaterThanOrEqual(textCount(), beforeDrag - 6,
                                    "Deletion must stop while the finger is held outside the key")
        assertStopped()

        for mode in ["数字键盘", "切换符号"] {
            app.buttons[mode].firstMatch.tap()
            let beforeHold = textCount()
            delete.press(forDuration: 0.8)
            XCTAssertLessThanOrEqual(textCount(), beforeHold - 4,
                                     "Repeat must survive rebuilding the \(mode) layout")
            XCTAssertGreaterThan(textCount(), 0)
            assertStopped()
        }
    }

    @MainActor
    func testInstalledExtensionGapTaps() {
        verifyInstalledExtensionGapTaps(dark: false)
    }

    @MainActor
    func testInstalledExtensionDarkGapTaps() {
        verifyInstalledExtensionGapTaps(dark: true)
    }

    /// Requires the extension installed and enabled; checks the code is shown
    /// as marked text inside a real UITextField, like the system keyboards.
    @MainActor
    func testInstalledExtensionInlineComposition() {
        verifyInstalledExtensionInlineComposition(textView: false)
    }

    @MainActor
    func testInstalledExtensionInlineCompositionInTextView() {
        verifyInstalledExtensionInlineComposition(textView: true)
    }

    @MainActor
    private func verifyInstalledExtensionInlineComposition(textView: Bool) {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-extension-test"] + (textView ? ["--text-view"] : [])
        app.launch()
        let field = textView ? app.textViews["extensionText"] : app.textFields["extensionText"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let mode = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["中", "英"])).firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 10), "The keyboard engine must be ready")
        if mode.label == "英" { mode.tap() }
        func value() -> String { field.value as? String ?? "" }

        app.buttons["n"].tap()
        app.buttons["i"].tap()
        XCTAssertEqual(value(), "ni", "The code is shown in the text field")
        app.buttons["删除"].tap()
        XCTAssertEqual(value(), "n")
        app.buttons["删除"].tap()
        XCTAssertEqual(value(), "", "Deleting the last code character leaves nothing behind")

        // Return before any commit (host not yet learned) still commits once.
        app.buttons["n"].tap()
        app.buttons["i"].tap()
        app.buttons["换行"].firstMatch.tap()
        XCTAssertEqual(value(), "ni")
        app.buttons["a"].tap()
        XCTAssertEqual(value(), "nia", "The first Return commits the code")
        for _ in 0..<3 { app.buttons["删除"].tap() }
        XCTAssertEqual(value(), "")

        app.buttons["n"].tap()
        app.buttons["i"].tap()
        let candidate = app.collectionViews.cells
            .matching(NSPredicate(format: "label BEGINSWITH %@", "候选词 ")).firstMatch
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        let expected = String(candidate.label.dropFirst("候选词 ".count))
        // The 中/英 toggle sits inside the space bar; tap away from it.
        app.buttons["空格"].coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).tap()
        XCTAssertEqual(value(), expected, "Space replaces the code with the candidate")
        let prediction = app.collectionViews.cells
            .matching(NSPredicate(format: "label BEGINSWITH %@", "联想词 ")).firstMatch
        XCTAssertTrue(prediction.waitForExistence(timeout: 5), "A commit shows next-word predictions")

        app.buttons["n"].tap()
        XCTAssertEqual(value(), expected + "n", "A new code follows the committed text")
        app.buttons["删除"].tap()
        XCTAssertEqual(value(), expected, "Deleting the last code character keeps the committed text")

        // A four-key shape code commits automatically and the next key continues.
        for key in ["b", "i", "r", "u", "n"] { app.buttons[key].tap() }
        XCTAssertEqual(value(), expected + "比如n", "Automatic commit keeps the caret after the text")

        // Return commits the raw code in one press: the next code must not
        // replace it, which it would if the code were still marked.
        app.buttons["删除"].tap()
        app.buttons["n"].tap()
        app.buttons["i"].tap()
        app.buttons["换行"].firstMatch.tap()
        XCTAssertEqual(value(), expected + "比如ni")
        app.buttons["a"].tap()
        XCTAssertEqual(value(), expected + "比如nia", "One Return press commits the code")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    private func verifyInstalledExtensionGapTaps(dark: Bool) {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-extension-test"]
        if dark { app.launchArguments.append("--dark-keyboard") }
        app.launch()
        let field = app.textFields["extensionText"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        XCTAssertTrue(app.buttons["数字键盘"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        // This test requires the signed extension installed and enabled with
        // Full Access. Wait for the real engine, rather than testing its fallback.
        let mode = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["中", "英"])).firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 10), "The keyboard engine must be ready")
        let space = app.buttons["空格"].frame
        if mode.label == "中" {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: space.maxX - 25, dy: space.maxY - 18)).tap()
        }
        let q = app.buttons["q"].frame
        let w = app.buttons["w"].frame
        let a = app.buttons["a"].frame
        func tap(_ point: CGPoint) {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        }
        // Check actual text committed by the out-of-process extension.
        tap(CGPoint(x: q.maxX + (w.minX - q.maxX) * 0.4, y: q.midY))
        XCTAssertEqual(field.value as? String, "q")
        tap(CGPoint(x: w.midX, y: w.maxY + (a.minY - w.maxY) * 0.4))
        XCTAssertEqual(field.value as? String, "qw")
        tap(CGPoint(x: 1, y: a.midY))
        XCTAssertEqual(field.value as? String, "qwa")
        tap(CGPoint(x: 1, y: q.midY))
        XCTAssertEqual(field.value as? String, "qwaq")
        tap(CGPoint(x: (q.maxX + w.minX) / 2, y: q.midY))
        XCTAssertEqual((field.value as? String)?.count, 5, "Exact midpoint must insert one character")
        let delete = app.buttons["删除"].frame
        tap(CGPoint(x: delete.minX - 2, y: delete.midY))
        XCTAssertEqual(field.value as? String, "qwaq")
        tap(CGPoint(x: space.midX, y: space.maxY + 2))
        XCTAssertEqual(field.value as? String, "qwaq ")
        app.buttons["数字键盘"].firstMatch.tap()
        let one = app.buttons["1"].frame
        let two = app.buttons["2"].frame
        tap(CGPoint(x: one.maxX + (two.minX - one.maxX) * 0.4, y: one.midY))
        XCTAssertEqual(field.value as? String, "qwaq 1")
        app.buttons["字母键盘"].firstMatch.tap()
        tap(CGPoint(x: space.maxX - 25, y: space.maxY - 18))
        let n = app.buttons["n"].frame
        let m = app.buttons["m"].frame
        tap(CGPoint(x: n.maxX + (m.minX - n.maxX) * 0.4, y: n.midY))
        let candidates = app.collectionViews.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "候选词 "))
        XCTAssertTrue(candidates.firstMatch.waitForExistence(timeout: 5))
        candidates.firstMatch.tap()
        XCTAssertGreaterThan((field.value as? String)?.count ?? 0, 6, "Chinese candidate must commit")
        let captured = app.screenshot()
        assertBackgroundIsContinuous(captured, app: app)
        let screenshot = XCTAttachment(screenshot: captured)
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    private func assertBackgroundIsContinuous(_ screenshot: XCUIScreenshot, app: XCUIApplication) {
        guard let image = screenshot.image.cgImage else {
            XCTFail("Screenshot has no pixel data")
            return
        }
        let scale = CGFloat(image.width) / app.frame.width
        let boundaryY = app.collectionViews.firstMatch.frame.minY
        let x = Int(app.frame.midX * scale)
        let above = Int((boundaryY - 3) * scale)
        let below = Int((boundaryY + 3) * scale)
        XCTAssertTrue(above >= 0 && below < image.height)
        guard above >= 0, below < image.height else { return }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                    bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        for channel in 0..<3 {
            let difference = abs(Int(pixels[(above * image.width + x) * 4 + channel])
                - Int(pixels[(below * image.width + x) * 4 + channel]))
            XCTAssertLessThanOrEqual(difference, 4, "Visible background seam above the candidate strip")
        }
    }

    @MainActor
    func testGapTapsInsertText() {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-touch-test"]
        app.launch()
        let q = app.buttons["q"]
        XCTAssertTrue(q.waitForExistence(timeout: 10))
        let w = app.buttons["w"]
        let a = app.buttons["a"]
        let output = app.staticTexts["typedText"]
        func tap(_ point: CGPoint) {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x, dy: point.y)).tap()
        }
        func expect(_ value: String) {
            XCTAssertTrue(NSPredicate(format: "label == %@", value)
                .evaluate(with: output), "Expected \(value), got \(output.label)")
        }

        // Horizontal gap, closer to Q; exercise both down and up outside its bounds.
        tap(CGPoint(x: q.frame.maxX + (w.frame.minX - q.frame.maxX) * 0.4, y: q.frame.midY))
        expect("q")
        // Vertical gap under W, closer to the first row.
        tap(CGPoint(x: w.frame.midX, y: w.frame.maxY + (a.frame.minY - w.frame.maxY) * 0.4))
        expect("qw")
        // The staggered second row has a much larger leading blank region.
        tap(CGPoint(x: 1, y: a.frame.midY))
        expect("qwa")
        // Outer padding beside the first row must also accept a touch.
        tap(CGPoint(x: 1, y: q.frame.midY))
        expect("qwaq")
        q.tap()
        expect("qwaqq")

        let delete = app.buttons["删除"]
        delete.tap()
        expect("qwaq")
        let space = app.buttons["空格"]
        tap(CGPoint(x: space.frame.midX, y: space.frame.maxY + 2))
        expect("qwaq ")
        app.buttons["数字键盘"].firstMatch.tap()
        let one = app.buttons["1"]
        XCTAssertTrue(one.waitForExistence(timeout: 5))
        let two = app.buttons["2"]
        tap(CGPoint(x: one.frame.maxX + (two.frame.minX - one.frame.maxX) * 0.4, y: one.frame.midY))
        expect("qwaq 1")
        app.buttons["切换符号"].firstMatch.tap()
        let bracket = app.buttons["【"]
        XCTAssertTrue(bracket.waitForExistence(timeout: 5))
        let nextBracket = app.buttons["】"]
        tap(CGPoint(x: bracket.frame.maxX + (nextBracket.frame.minX - bracket.frame.maxX) * 0.4,
                    y: bracket.frame.midY))
        expect("qwaq 1【")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testFunctionKeysAndDragCancellation() {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-touch-test"]
        app.launch()
        XCTAssertTrue(app.buttons["q"].waitForExistence(timeout: 10))
        let output = app.staticTexts["typedText"]
        func coordinate(_ point: CGPoint) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x, dy: point.y))
        }

        let shift = app.buttons["大写"].firstMatch
        coordinate(CGPoint(x: 1, y: shift.frame.midY)).tap()
        XCTAssertTrue(app.buttons["Q"].waitForExistence(timeout: 5))
        app.buttons["Q"].tap()
        XCTAssertEqual(output.label, "Q")

        let q = app.buttons["q"].frame
        let w = app.buttons["w"].frame
        let gap = coordinate(CGPoint(x: q.maxX + (w.minX - q.maxX) * 0.4, y: q.midY))
        gap.tap()
        XCTAssertEqual(output.label, "Qq")
        gap.press(forDuration: 0.05, thenDragTo: app.buttons["t"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertEqual(output.label, "Qq", "Dragging away must cancel the original key")

        let delete = app.buttons["删除"].frame
        let deleteGap = coordinate(CGPoint(x: delete.minX - 2, y: delete.midY))
        deleteGap.tap()
        XCTAssertEqual(output.label, "Q", "A delete tap must delete exactly once")
        deleteGap.press(forDuration: 0.4)
        XCTAssertEqual(output.label, "empty")

        let space = app.buttons["空格"].frame
        // The nested language button must not become a Space tap.
        coordinate(CGPoint(x: space.maxX - 25, y: space.maxY - 18)).tap()
        XCTAssertEqual(output.label, "empty")
        coordinate(CGPoint(x: space.midX, y: space.maxY + 2)).tap()
        XCTAssertEqual(output.label, " ")
        let enter = app.buttons["换行"].frame
        coordinate(CGPoint(x: enter.maxX + 2, y: enter.midY)).tap()
        XCTAssertEqual(output.label, " \n")
        app.collectionViews.cells.firstMatch.tap()
        XCTAssertEqual(output.label, " \n，", "The candidate strip must keep its own touch handling")
    }

    @MainActor
    func testShiftUppercaseAndCapsLock() {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-touch-test"]
        app.launch()
        let shift = app.buttons["大写"].firstMatch
        XCTAssertTrue(shift.waitForExistence(timeout: 10))
        let output = app.staticTexts["typedText"]

        shift.tap()
        XCTAssertTrue(app.buttons["Q"].waitForExistence(timeout: 5))
        app.buttons["Q"].tap()
        XCTAssertEqual(output.label, "Q")

        shift.tap()
        shift.tap()
        XCTAssertTrue(app.buttons["Q"].waitForExistence(timeout: 5))
        app.buttons["Q"].tap()
        app.buttons["W"].tap()
        XCTAssertEqual(output.label, "QQW", "Double-tapping Shift enables caps lock")

        shift.tap()
        XCTAssertTrue(app.buttons["q"].waitForExistence(timeout: 5))
        app.buttons["q"].tap()
        XCTAssertEqual(output.label, "QQWq", "Tapping Shift again disables caps lock")
    }

    @MainActor
    func testSpacebarCursorTrackpadDrag() {
        let app = XCUIApplication()
        app.launchArguments = ["--keyboard-touch-test"]
        app.launch()
        let q = app.buttons["q"]
        XCTAssertTrue(q.waitForExistence(timeout: 10))
        let output = app.staticTexts["typedText"]

        app.buttons["a"].tap()
        app.buttons["b"].tap()
        app.buttons["c"].tap()
        XCTAssertEqual(output.label, "abc")

        // Drag horizontally left across the spacebar (away from the trailing 中/英 button).
        let space = app.buttons["空格"]
        let dragStart = space.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        let dragLeft = space.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.5))
        dragStart.press(forDuration: 0.05, thenDragTo: dragLeft)

        // Trackpad drag must suppress space insertion and move caret left before 'c'.
        XCTAssertEqual(output.label, "abc", "Trackpad drag must not insert a space")
        app.buttons["x"].tap()
        XCTAssertTrue(output.label.contains("x") && !output.label.hasSuffix("x") && !output.label.contains(" "),
                      "Expected caret moved left before typing 'x', got: \(output.label)")
    }
}

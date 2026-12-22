import AppKit
@testable import MarkdownEngine
import XCTest
@testable import NotchNotes

@MainActor
final class ListReturnTests: XCTestCase {
    func testReturn() throws {
        for (before, after) in [
            ("- [x] 好|", "- [x] 好\n- [ ] |"),
            ("- [ ]|", "|"),
            ("\t- [ ] |", "- [ ] |"),
            ("  - [x] |", "- [ ] |"),
            ("- [x] |甲", "- [ ] |\n- [x] 甲"),
            ("|- [x] 甲", "- [ ] |\n- [x] 甲"),
            ("\t- [ ] 甲|乙", "\t- [ ] 甲\n\t- [ ] |乙"),
            ("- |甲", "- |\n- 甲"),
            ("\t- |", "- |"),
            ("- |", "|"),
            ("- 甲|乙", "- 甲\n- |乙"),
            ("9. 甲|乙\n10. 丙", "9. 甲\n10. |乙\n11. 丙"),
            ("9. |甲", "9. |\n10. 甲"),
            ("1. |", "|"),
            ("1. 父\n\ta. |", "1. 父\n2. |"),
            ("9. 甲|", "9. 甲\n10. |"),
            ("- [ ] 甲|", "- [ ] 甲\n- [ ] |"),
            ("- [ ] |", "|"),
            (" ```\n- [ ] 甲|\n```", " ```\n- [ ] 甲\n|\n```")
        ] {
            let f = try ListEnterFixture.make(text: before.replacingOccurrences(of: "|", with: ""))
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.returnKey(at: before.prefix { $0 != "|" }.utf16.count, in: tv)
            XCTAssertEqual(tv.string, after.replacingOccurrences(of: "|", with: ""), before)
            XCTAssertEqual(tv.selectedRange().location, after.prefix { $0 != "|" }.utf16.count, before)
        }
    }

    func testCommandsAndUndo() throws {
        for slash in [false, true] {
            let f = try ListEnterFixture.make(text: slash ? "/todo" : "")
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            if slash {
                f.slashSession.update(text: tv.string, selectedRange: tv.selectedRange())
                let item = try XCTUnwrap(f.slashSession.filteredItems.first)
                XCTAssertTrue(f.editorState.commitSlashCommand(item, slashSession: f.slashSession, fallbackText: tv.string))
            } else {
                f.editorState.applyMarkdownCommand(.todoList)
            }
            f.spin()
            tv.insertText("好", replacementRange: tv.selectedRange())
            f.spin()
            f.pressReturn(tv)
            XCTAssertEqual(tv.string, "- [ ] 好\n- [ ] ")
            if tv.string.utf16.count >= 11 {
                XCTAssertEqual(tv.textStorage?.attribute(.taskCheckbox, at: 10, effectiveRange: nil) as? Bool, false)
            }
            f.pressReturn(tv)
            XCTAssertEqual(tv.string, "- [ ] 好\n")
            tv.undoManager?.undo()
            XCTAssertEqual(tv.string, "- [ ] 好\n- [ ] ")
            tv.undoManager?.undo()
            XCTAssertEqual(tv.string, "- [ ] 好")
            tv.insertText("甲\n乙", replacementRange: tv.selectedRange())
            XCTAssertEqual(tv.string, "- [ ] 好甲\n乙")
        }
    }

    func testMarkedReturn() throws {
        let f = try ListEnterFixture.make(text: "- [ ] ")
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView())
        f.window.makeFirstResponder(tv)
        tv.setMarkedText("好", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, "- [ ] 好")
    }

    private func saveAfterShot(_ host: NSView?, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["NOTCH_RETURN_AFTER_DIR"], let host else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: url.appendingPathComponent(name + ".png"))
    }

    func testSelectionInsideTaskPrefixReturnDoesNotLeaveBulletDot() throws {
        let f = try ListEnterFixture.make(text: "# 1111\n\n- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] 大家觉得基督教", usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView())
        f.window.makeFirstResponder(tv)
        let lineStart = (tv.string as NSString).range(of: "- [ ] 大家觉得基督教").location

        // Selection starting inside `[ ]` and covering the rest of the line must not slice `- [ ] ` into `- `.
        tv.setSelectedRange(NSRange(location: lineStart + 2, length: 11))
        f.spin(0.05)
        f.pressReturn(tv)
        f.spin(0.08)
        XCTAssertEqual(tv.string, "# 1111\n\n- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] \n- [ ] ")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: lineStart + 13, length: 0))
        var dots = 0
        tv.textStorage?.enumerateAttribute(.bulletDot, in: NSRange(location: 0, length: (tv.string as NSString).length)) { v, _, _ in
            if (v as? Bool) == true { dots += 1 }
        }
        XCTAssertEqual(dots, 0)
        try saveAfterShot(f.window.contentView, name: "fixed-prefix-selection-return")

        // Selection contained entirely inside `[ ]` inserts an empty task above without splitting the prefix.
        let f2 = try ListEnterFixture.make(text: "- [ ] 大家觉得基督教", usePanel: true)
        defer { f2.cleanup() }
        let tv2 = try XCTUnwrap(f2.textView())
        f2.window.makeFirstResponder(tv2)
        tv2.setSelectedRange(NSRange(location: 2, length: 3))
        f2.spin(0.05)
        f2.pressReturn(tv2)
        f2.spin(0.08)
        XCTAssertEqual(tv2.string, "- [ ] \n- [ ] 大家觉得基督教")
        XCTAssertEqual(tv2.selectedRange(), NSRange(location: 6, length: 0))
    }

    func testTypingAttributesDoNotLeakBulletDotOrKernIntoIMEComposition() throws {
        let doc = "- [ ] 大家觉得基督教\n\n- 几点几点到家"
        let f = try ListEnterFixture.make(text: doc, usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView())
        f.window.makeFirstResponder(tv)
        let dashLoc = (doc as NSString).range(of: "- 几点").location
        tv.setSelectedRange(NSRange(location: dashLoc, length: 0))
        f.spin(0.05)
        XCTAssertNil(tv.typingAttributes[.bulletDot])
        XCTAssertNil(tv.typingAttributes[.kern])
        tv.setMarkedText("dajia", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        f.spin(0.05)
        let marked = tv.markedRange()
        XCTAssertGreaterThan(marked.length, 0)
        var leakedDots = 0
        tv.textStorage?.enumerateAttribute(.bulletDot, in: marked) { v, _, _ in
            if (v as? Bool) == true { leakedDots += 1 }
        }
        XCTAssertEqual(leakedDots, 0)
        try saveAfterShot(f.window.contentView, name: "fixed-typing-attr-leak-ime")
    }

    func testMultiSpaceTaskPrefixDoesNotRenderBulletDot() throws {
        let f = try ListEnterFixture.make(text: "-  [ ] 大家觉得基督教", usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView())
        let storage = try XCTUnwrap(tv.textStorage)
        var dots = 0
        var boxes = 0
        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.bulletDot, in: full) { v, _, _ in if (v as? Bool) == true { dots += 1 } }
        storage.enumerateAttribute(.taskCheckbox, in: full) { v, _, _ in if v != nil { boxes += 1 } }
        XCTAssertEqual(dots, 0)
        XCTAssertEqual(boxes, 1)
    }

    func testWeTypeNewlineWithListPrefixDoesNotTurnTodoIntoBullet() throws {
        // 1. Single-call IME newline + bullet prefix (e.g. WeType sending `"\n- "` / `"\r- "` / `"\n• "`)
        for payload in ["\n- ", "\r- ", "\n• ", "\r\n- ", "\r", "\r\n"] {
            let f = try ListEnterFixture.make(text: "- [ ] 大家大家都就", usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            tv.insertText(payload, replacementRange: NSRange(location: NSNotFound, length: 0))
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- [ ] 大家大家都就\n- [ ] ", "non-empty todo payload=\(payload.debugDescription)")
            XCTAssertEqual(tv.selectedRange(), NSRange(location: tv.string.utf16.count, length: 0))
            var dots = 0
            tv.textStorage?.enumerateAttribute(.bulletDot, in: NSRange(location: 0, length: (tv.string as NSString).length)) { v, _, _ in
                if (v as? Bool) == true { dots += 1 }
            }
            XCTAssertEqual(dots, 0, "payload=\(payload.debugDescription)")

            // Empty todo receiving WeType's Return + prefix exits cleanly without leaving `- `.
            tv.insertText(payload, replacementRange: NSRange(location: NSNotFound, length: 0))
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- [ ] 大家大家都就\n", "empty todo exit payload=\(payload.debugDescription)")
        }
    }

    func testWeTypeTwoStepAppendListPrefixSuppressedAfterListReturn() throws {
        // 2a. Return on non-empty todo, followed immediately by WeType's atomic `insertText("- ")`
        do {
            let f = try ListEnterFixture.make(text: "- [ ] 大家大家都就", usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            f.pressReturn(tv)
            tv.insertText("- ", replacementRange: NSRange(location: NSNotFound, length: 0))
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- [ ] 大家大家都就\n- [ ] ")
            XCTAssertEqual(tv.selectedRange(), NSRange(location: tv.string.utf16.count, length: 0))

            // 2b. Second Return exits empty todo to blank line, followed immediately by WeType's `insertText("- ")`
            f.pressReturn(tv)
            tv.insertText("- ", replacementRange: NSRange(location: NSNotFound, length: 0))
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- [ ] 大家大家都就\n")
            var dots = 0
            tv.textStorage?.enumerateAttribute(.bulletDot, in: NSRange(location: 0, length: (tv.string as NSString).length)) { v, _, _ in
                if (v as? Bool) == true { dots += 1 }
            }
            XCTAssertEqual(dots, 0)
        }

        // 2c. Normal human typing `-` then ` ` right after exiting a todo must still create a bullet!
        do {
            let f = try ListEnterFixture.make(text: "- [ ] 大家大家都就\n- [ ] ", usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            f.pressReturn(tv) // exits to "- [ ] 大家大家都就\n"
            f.pressKey(tv, characters: "-", keyCode: 27)
            f.pressKey(tv, characters: " ", keyCode: 49)
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- [ ] 大家大家都就\n- ")
        }

        // 2d. Unordered list exit + WeType `insertText("- ")` does not re-insert a bullet dot
        do {
            let f = try ListEnterFixture.make(text: "- 几点几点到家\n- ", usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
            f.pressReturn(tv)
            tv.insertText("- ", replacementRange: NSRange(location: NSNotFound, length: 0))
            f.spin(0.06)
            XCTAssertEqual(tv.string, "- 几点几点到家\n")
        }

        // 2e. `insertNewlineIgnoringFieldEditor:` while composing unmarks text cleanly
        do {
            let f = try ListEnterFixture.make(text: "- [ ] ", usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView())
            f.window.makeFirstResponder(tv)
            tv.setMarkedText("好", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 6, length: 0))
            tv.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
            XCTAssertFalse(tv.hasMarkedText())
            XCTAssertEqual(tv.string, "- [ ] 好")
        }
    }
}

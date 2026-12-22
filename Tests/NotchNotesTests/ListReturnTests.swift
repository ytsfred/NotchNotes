import AppKit
import MarkdownEngine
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
}

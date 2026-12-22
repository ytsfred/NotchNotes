import AppKit
import XCTest
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
final class ListRenderTests: XCTestCase {
    func testLayoutAndToggle() throws {
        let f = try ListEnterFixture.make(text: "正文\n\n- [ ] 甲乙\n- 甲乙\n10. 甲乙\n  - 甲乙")
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView() as? NativeTextView)
        func rect(_ offset: Int) -> CGRect {
            tv.firstRect(forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil)
        }
        let left = rect(0).minX
        XCTAssertEqual(rect(0).height, 26)
        XCTAssertEqual(rect(3).height, 18)
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        f.spin()
        XCTAssertEqual(rect(3).height, 18)
        for offset in [10, 15, 22, 29] {
            XCTAssertEqual(rect(offset).minX - left, offset == 29 ? 44 : 22, accuracy: 0.5)
        }
        for (dx, dy) in [(1.0, -10.0), (21.0, 10.0)] {
            let point = f.window.convertPoint(fromScreen: NSPoint(x: left + dx, y: rect(4).midY + dy))
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: f.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            XCTAssertEqual(tv.toggleTaskCheckboxIfHit(event: event), true)
            XCTAssertEqual(tv.string.contains("[x]"), dx == 1)
        }
    }

    func testBlankLineBetweenListsHasSymmetricVerticalSpacing() throws {
        let text = "- [ ] 大家大家都就\n\n- 是大家都觉得骄傲"
        let f = try ListEnterFixture.make(text: text, theme: .light, usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView() as? NativeTextView)
        let tlm = try XCTUnwrap(tv.textLayoutManager)
        let storage = try XCTUnwrap(tv.textStorage)

        var fragments: [(frame: CGRect, baselineY: CGFloat, baselineOffset: CGFloat)] = []
        let tcs = try XCTUnwrap(tlm.textContentManager as? NSTextContentStorage)
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
            let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
            let bo = (storage.attribute(.baselineOffset, at: start, effectiveRange: nil) as? CGFloat) ?? 0
            if let lf = frag.textLineFragments.first {
                let loc0 = lf.locationForCharacter(at: 0)
                fragments.append((frag.layoutFragmentFrame, frag.layoutFragmentFrame.minY + lf.typographicBounds.minY + loc0.y, bo))
            }
            return true
        }
        XCTAssertEqual(fragments.count, 3)
        // Line 0 (todo): 26pt, Line 1 (blank): 18pt, Line 2 (bullet): 26pt
        XCTAssertEqual(fragments[0].frame.height, 26, accuracy: 0.5)
        XCTAssertEqual(fragments[1].frame.height, 18, accuracy: 0.5)
        XCTAssertEqual(fragments[2].frame.height, 26, accuracy: 0.5)
        XCTAssertGreaterThan(fragments[0].baselineOffset, 3.0)
        XCTAssertEqual(fragments[1].baselineOffset, 0.0, accuracy: 0.1)
        XCTAssertGreaterThan(fragments[2].baselineOffset, 3.0)

        // Compare visual gap from Line 0 glyph box bottom to blank caret top vs blank caret bottom to Line 2 glyph box top.
        let bodyFont = NSFont.systemFont(ofSize: NoteMetrics.body)
        let line0GlyphBottom = (fragments[0].baselineY - fragments[0].baselineOffset) + abs(bodyFont.descender)
        let blankTop = fragments[1].frame.minY
        let blankBottom = fragments[1].frame.maxY
        let line2GlyphTop = (fragments[2].baselineY - fragments[2].baselineOffset) - bodyFont.ascender

        let gapAboveCaret = blankTop - line0GlyphBottom
        let gapBelowCaret = line2GlyphTop - blankBottom
        XCTAssertGreaterThanOrEqual(gapAboveCaret, 4.5, "Caret should not crowd the bottom of the previous line")
        XCTAssertEqual(gapAboveCaret, gapBelowCaret, accuracy: 1.0, "Blank line gaps above and below caret should be symmetric")

        // Cap-height box (baseline to capHeight) should also sit centered inside the 26pt line box.
        let line0CapBottomGap = blankTop - (fragments[0].baselineY - fragments[0].baselineOffset)
        let line2CapTopGap = ((fragments[2].baselineY - fragments[2].baselineOffset) - bodyFont.capHeight) - blankBottom
        XCTAssertEqual(line0CapBottomGap, line2CapTopGap, accuracy: 1.0, "Cap-height box should sit centered vertically")
    }

    func testSnapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["NOTCH_LIST_RENDER_DIR"] else {
            throw XCTSkip("仅离屏截图时运行")
        }
        for light in [false, true] {
            let sample = "# 1111\n\n- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] 大家觉得基督教\n\n- 几点几点到家\n\t- 就嗲嗲\n\t- 打卡机大家"
            let nested = "# 1111\n\n- [x] 好的好的好的\n- [ ] 大家都觉得电话\n\t- 几点几点到家\n\t\t- [ ] 这是一条很长很长的待办，换行之后应该仍然和上方文字的左边对齐，不能跑到圆圈下面。\n\n9. 大家觉得基督教\n10. 有序列表也对齐\n11. 打卡机大家"
            for (name, text) in [("原文", sample), ("三级", nested), ("回车", "- [ ] 大家觉得基督教")] {
                let f = try ListEnterFixture.make(text: text, theme: light ? .light : .dark)
                defer { f.cleanup() }
                let host = try XCTUnwrap(f.window.contentView)
                let tv = try XCTUnwrap(f.textView())
                f.window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                f.window.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
                if light && name == "三级" { f.drawer.focusTimer.start(title: "测试") }
                defer { f.drawer.focusTimer.stop() }
                for step in 1...(name == "回车" ? 3 : 1) {
                    if step > 1 { f.pressReturn(tv) }
                    f.spin()
                    host.layoutSubtreeIfNeeded()
                    if light && name == "三级" {
                        let alt = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: alt)).cgContext
                        context.translateBy(x: 0, y: host.bounds.height)
                        context.scaleBy(x: 1, y: -1)
                        host.layer?.render(in: context)
                        try alt.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("图层.png"))
                    }
                    if name == "回车" {
                        let caret = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: nil)
                        XCTAssertEqual(caret.height, step == 3 ? 18 : 26)
                        if step > 1 { XCTAssertEqual(caret.minX, step == 2 ? 42 : 20, accuracy: 0.5) }
                    }
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let file = (light ? "浅色" : "深色") + name + String(step) + ".png"
                    try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
                }
            }
        }
    }
}

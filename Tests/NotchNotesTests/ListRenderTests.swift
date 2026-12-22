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
        XCTAssertEqual(rect(0).height, 19, accuracy: 0.5)
        XCTAssertEqual(rect(3).height, 19, accuracy: 0.5)
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        f.spin()
        XCTAssertEqual(rect(3).height, 19, accuracy: 0.5)
        // Consecutive single-line list items keep a comfortable 25pt visual pitch (19 + 3 + 3).
        XCTAssertEqual(rect(10).minY - rect(15).minY, 25, accuracy: 0.5)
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
        let cases: [(name: String, text: String, blankIndex: Int)] = [
            ("lists", "- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] 大家大家都就\n\n- 是大家都觉得骄傲", 3),
            ("body", "普通正文第一段\n普通正文第二段\n\n普通正文第三段", 2)
        ]

        let bodyFont = NSFont.systemFont(ofSize: NoteMetrics.body)
        for item in cases {
            let f = try ListEnterFixture.make(text: item.text, theme: .light, usePanel: true)
            defer { f.cleanup() }
            let tv = try XCTUnwrap(f.textView() as? NativeTextView)
            let tlm = try XCTUnwrap(tv.textLayoutManager)
            let storage = try XCTUnwrap(tv.textStorage)
            let tcs = try XCTUnwrap(tlm.textContentManager as? NSTextContentStorage)

            var lines: [(box: CGRect, baselineY: CGFloat, baselineOffset: CGFloat)] = []
            tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
                let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
                let bo = (storage.attribute(.baselineOffset, at: start, effectiveRange: nil) as? CGFloat) ?? 0
                if let lf = frag.textLineFragments.first {
                    let tb = lf.typographicBounds
                    let loc0 = lf.locationForCharacter(at: 0)
                    let absBox = CGRect(
                        x: frag.layoutFragmentFrame.minX + tb.minX,
                        y: frag.layoutFragmentFrame.minY + tb.minY,
                        width: tb.width,
                        height: tb.height
                    )
                    lines.append((absBox, absBox.minY + loc0.y, bo))
                }
                return true
            }
            XCTAssertEqual(lines.count, item.blankIndex + 2, item.name)

            // No baselineOffset hack anywhere; natural 19pt line boxes & 25pt item rhythm.
            for (idx, line) in lines.enumerated() {
                XCTAssertEqual(line.baselineOffset, 0, accuracy: 0.01, "\(item.name) line \(idx)")
                XCTAssertEqual(line.box.height, 19, accuracy: 0.5, "\(item.name) line \(idx)")
            }
            if item.blankIndex >= 2 {
                let itemPitch = lines[1].box.minY - lines[0].box.minY
                XCTAssertGreaterThanOrEqual(itemPitch, 24.0, item.name)
                XCTAssertLessThanOrEqual(itemPitch, 26.0, item.name)
            }

            let prev = lines[item.blankIndex - 1]
            let blank = lines[item.blankIndex]
            let next = lines[item.blankIndex + 1]

            let prevGlyphBottom = prev.baselineY + abs(bodyFont.descender)
            let nextGlyphTop = next.baselineY - bodyFont.ascender
            let gapAboveCaret = blank.box.minY - prevGlyphBottom
            let gapBelowCaret = nextGlyphTop - blank.box.maxY
            XCTAssertGreaterThanOrEqual(gapAboveCaret, 5.0, "\(item.name): caret must not crowd previous line")
            XCTAssertGreaterThanOrEqual(gapBelowCaret, 5.0, "\(item.name): caret must have balanced space below")
            XCTAssertEqual(gapAboveCaret, gapBelowCaret, accuracy: 1.0, "\(item.name): blank line gaps above/below caret must be symmetric")
        }
    }

    func testWrappedListItemKeepsMarkerAlignedToFirstLine() throws {
        let doc = "- [ ] 这是一条很长很长的待办事项，自动换行之后第二行应该严格对齐第一行文字，而且圆圈必须对齐第一行。\n- 无序列表长文本自动折行检查：圆点应该停在第一行居中位置，折行行距自然舒适。"
        let f = try ListEnterFixture.make(text: doc, theme: .dark, usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView() as? NativeTextView)
        let tlm = try XCTUnwrap(tv.textLayoutManager)
        tlm.ensureLayout(for: tlm.documentRange)

        var frags: [NSTextLayoutFragment] = []
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
            frags.append(frag)
            return true
        }
        XCTAssertEqual(frags.count, 2)
        for (idx, frag) in frags.enumerated() {
            XCTAssertGreaterThanOrEqual(frag.textLineFragments.count, 2, "Item \(idx) should wrap to >= 2 lines")
            let line0 = frag.textLineFragments[0]
            let line1 = frag.textLineFragments[1]
            XCTAssertEqual(line0.typographicBounds.height, 19, accuracy: 0.5)
            XCTAssertEqual(line1.typographicBounds.height, 19, accuracy: 0.5)
            let wrapPitch = line1.typographicBounds.minY - line0.typographicBounds.minY
            XCTAssertEqual(wrapPitch, 22, accuracy: 0.5, "Wrapped line pitch should be 19 + 3 = 22pt")
            // Marker characters live in line0's characterRange, never line1.
            XCTAssertTrue(NSLocationInRange(0, line0.characterRange))
            XCTAssertFalse(NSLocationInRange(0, line1.characterRange))
        }
    }

    func testIMECompositionAlignmentAndCaretHeight() throws {
        let initial = "- 就是觉得就大家都\n- 打卡打卡打卡的\n\t- 大家大家都\n\n"
        let f = try ListEnterFixture.make(text: initial, theme: .dark, usePanel: true)
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView() as? NativeTextView)
        let tlm = try XCTUnwrap(tv.textLayoutManager)
        let tcs = try XCTUnwrap(tlm.textContentManager as? NSTextContentStorage)
        let storage = try XCTUnwrap(tv.textStorage)
        f.window.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: (initial as NSString).length, length: 0))
        f.spin(0.05)
        // Create the new todo line via the real editor command (runs restyle just like real editing)
        f.editorState.applyMarkdownCommand(.todoList)
        f.spin(0.06)

        let todoLineStart = (tv.string as NSString).range(of: "- [ ] ").location
        let todoContentLoc = (tv.string as NSString).length

        // Enter IME composition (marked text) with an NSAttributedString carrying underline
        // attributes, matching real macOS/WeType IMK `setMarkedText` behavior (no baselineOffset).
        let marked = "d'd'd'h'd'ha"
        let markedAttr = NSAttributedString(string: marked, attributes: [
            .underlineStyle: NSUnderlineStyle.thick.rawValue,
            .underlineColor: NSColor.systemBlue
        ])
        tv.setMarkedText(
            markedAttr,
            selectedRange: NSRange(location: marked.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        f.spin(0.08)
        tlm.ensureLayout(for: tlm.documentRange)

        func measureLine(charIndex: Int, markerIndex: Int) -> (
            visualBaselineY: CGFloat,
            checkboxCenterY: CGFloat,
            charBaselineOffset: CGFloat,
            markerBaselineOffset: CGFloat,
            caretHeight: CGFloat,
            lineBoxHeight: CGFloat
        ) {
            var fragOriginY: CGFloat = 0
            var charLocalBaselineY: CGFloat = 0
            var markerLocalBaselineY: CGFloat = 0
            var lineHeight: CGFloat = 0
            tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
                let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
                let end = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.endLocation)
                if charIndex >= start && charIndex < end, let lf = frag.textLineFragments.first {
                    fragOriginY = frag.layoutFragmentFrame.minY
                    let tb = lf.typographicBounds
                    charLocalBaselineY = tb.minY + lf.locationForCharacter(at: charIndex - start).y
                    markerLocalBaselineY = tb.minY + lf.locationForCharacter(at: markerIndex - start).y
                    lineHeight = tb.height
                    return false
                }
                return true
            }
            let charBO = (storage.attribute(.baselineOffset, at: charIndex, effectiveRange: nil) as? CGFloat) ?? 0
            let markerBO = (storage.attribute(.baselineOffset, at: markerIndex, effectiveRange: nil) as? CGFloat) ?? 0
            let bodyFont = NSFont.systemFont(ofSize: NoteMetrics.body)
            let visualBaseline = fragOriginY + charLocalBaselineY - charBO
            let checkboxCenter = fragOriginY + markerLocalBaselineY - markerBO - bodyFont.capHeight / 2
            let caretH = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: nil).height
            return (visualBaseline, checkboxCenter, charBO, markerBO, caretH, lineHeight)
        }

        let composing = measureLine(charIndex: todoContentLoc, markerIndex: todoLineStart + 2)

        // Commit Chinese candidate "对对对好的哈"
        tv.insertText("对对对好的哈", replacementRange: NSRange(location: NSNotFound, length: 0))
        f.spin(0.08)
        tlm.ensureLayout(for: tlm.documentRange)

        let committed = measureLine(charIndex: todoContentLoc, markerIndex: todoLineStart + 2)
        let bodyFont = NSFont.systemFont(ofSize: NoteMetrics.body)

        // 1. Zero baselineOffset hack in both composing & committed states
        XCTAssertEqual(composing.charBaselineOffset, 0, accuracy: 0.01, "Marked text must not rely on baselineOffset")
        XCTAssertEqual(committed.charBaselineOffset, 0, accuracy: 0.01, "Committed text must not rely on baselineOffset")
        // 2. Marked text and committed text sit on the exact same visual baseline (<= 0.5pt)
        XCTAssertEqual(
            composing.visualBaselineY,
            committed.visualBaselineY,
            accuracy: 0.5,
            "IME marked text sank relative to committed text (jump=\(composing.visualBaselineY - committed.visualBaselineY)pt)"
        )
        // 3. Marked text visual center aligns with the task checkbox circle center
        let composingVisualCenterY = composing.visualBaselineY - bodyFont.capHeight / 2
        XCTAssertEqual(
            composingVisualCenterY,
            composing.checkboxCenterY,
            accuracy: 0.5,
            "IME marked text must stay vertically centered with checkbox circle"
        )
        // 4. Natural caret height (<= 22pt, never a 26-29pt tall pole)
        XCTAssertLessThanOrEqual(composing.caretHeight, 22.0, "Composing caret must not be a tall pole (got \(composing.caretHeight)pt)")
        XCTAssertLessThanOrEqual(committed.caretHeight, 22.0, "Committed caret must not be a tall pole (got \(committed.caretHeight)pt)")
        XCTAssertGreaterThanOrEqual(composing.caretHeight, 16.0)
        XCTAssertEqual(composing.caretHeight, committed.caretHeight, accuracy: 0.5)
    }

    func testIMELineHeightComparisonSnapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["NOTCH_IME_LINEHEIGHT_SHOT_DIR"] else {
            throw XCTSkip("仅对比截图采集时运行")
        }
        let outURL = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        func renderWithCaret(fixture f: ListEnterFixture, tv: NSTextView, light: Bool, filename: String) throws -> (caretRectHost: CGRect, rep: NSBitmapImageRep) {
            let host = try XCTUnwrap(f.window.contentView)
            f.window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            f.spin(0.08)
            host.layoutSubtreeIfNeeded()
            tv.textLayoutManager?.ensureLayout(for: tv.textLayoutManager!.documentRange)

            let screenCaret = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: nil)
            let windowCaret = f.window.convertFromScreen(screenCaret)
            let hostCaret = host.convert(windowCaret, from: nil)

            let scale: CGFloat = 2.0
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(host.bounds.width * scale),
                pixelsHigh: Int(host.bounds.height * scale),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            rep.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: rep)

            NSGraphicsContext.saveGraphicsState()
            let baseCtx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.current = baseCtx
            // Draw explicit real caretRect bar so before/after screenshots show true caret height & placement.
            // `NSGraphicsContext(bitmapImageRep:)` is bottom-up; convert from flipped host coordinates.
            let caretColor: NSColor = light
                ? NSColor(calibratedRed: 0.12, green: 0.45, blue: 0.92, alpha: 0.95)
                : NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.96, alpha: 0.95)
            caretColor.setFill()
            let drawY = host.isFlipped ? (host.bounds.height - hostCaret.maxY) : hostCaret.minY
            let drawRect = CGRect(x: hostCaret.minX.rounded(), y: drawY, width: 1.5, height: hostCaret.height)
            NSBezierPath(roundedRect: drawRect, xRadius: 0.75, yRadius: 0.75).fill()
            NSGraphicsContext.restoreGraphicsState()

            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: outURL.appendingPathComponent(filename))
            return (hostCaret, rep)
        }

        for light in [false, true] {
            let prefix = light ? "light" : "dark"

            // Scene 1 (IME composing) & Scene 2 (committed)
            do {
                let doc = "- 就是觉得就大家都\n- 打卡打卡打卡的\n\t- 大家大家都\n\n"
                let f = try ListEnterFixture.make(text: doc, theme: light ? .light : .dark, usePanel: true)
                defer { f.cleanup() }
                let tv = try XCTUnwrap(f.textView() as? NativeTextView)
                f.window.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: (doc as NSString).length, length: 0))
                f.spin(0.05)
                f.editorState.applyMarkdownCommand(.todoList)
                f.spin(0.06)

                let marked = "d'd'd'h'd'ha"
                let markedAttr = NSAttributedString(string: marked, attributes: [
                    .underlineStyle: NSUnderlineStyle.thick.rawValue,
                    .underlineColor: NSColor.systemBlue
                ])
                tv.setMarkedText(markedAttr, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                let s1 = try renderWithCaret(fixture: f, tv: tv, light: light, filename: "\(prefix)-scene1-ime-composing.png")
                print("SHOT \(prefix)-scene1-ime-composing caretHost=\(s1.caretRectHost)")

                tv.insertText("对对对好的哈", replacementRange: NSRange(location: NSNotFound, length: 0))
                let s2 = try renderWithCaret(fixture: f, tv: tv, light: light, filename: "\(prefix)-scene2-ime-committed.png")
                print("SHOT \(prefix)-scene2-ime-committed caretHost=\(s2.caretRectHost)")
            }

            // Scene 3: 3 todos + blank line with caret + unordered list
            do {
                let doc = "- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] 大家大家都就\n\n- 是大家都觉得骄傲\n- 第二条无序列表"
                let f = try ListEnterFixture.make(text: doc, theme: light ? .light : .dark, usePanel: true)
                defer { f.cleanup() }
                let tv = try XCTUnwrap(f.textView() as? NativeTextView)
                f.window.makeFirstResponder(tv)
                let blankLoc = (doc as NSString).range(of: "\n\n").location + 1
                tv.setSelectedRange(NSRange(location: blankLoc, length: 0))
                let s3 = try renderWithCaret(fixture: f, tv: tv, light: light, filename: "\(prefix)-scene3-blank-between-lists.png")
                print("SHOT \(prefix)-scene3-blank-between-lists caretHost=\(s3.caretRectHost)")
            }

            // Scene 4: Wrapped long todo / bullet + headings + quote + code
            do {
                let doc = "# 标题一\n\n- [ ] 这是一条很长很长的待办事项，自动换行之后第二行应该严格对齐第一行文字，而且圆圈必须对齐第一行。\n- 无序列表长文本自动折行检查：圆点应该停在第一行居中位置，折行行距自然舒适。\n\n普通正文第一段\n\n普通正文第二段"
                let f = try ListEnterFixture.make(text: doc, theme: light ? .light : .dark, usePanel: true)
                defer { f.cleanup() }
                let tv = try XCTUnwrap(f.textView() as? NativeTextView)
                f.window.makeFirstResponder(tv)
                let blankBodyLoc = (doc as NSString).range(of: "普通正文第一段\n\n").location + "普通正文第一段\n".utf16.count
                tv.setSelectedRange(NSRange(location: blankBodyLoc, length: 0))
                let s4 = try renderWithCaret(fixture: f, tv: tv, light: light, filename: "\(prefix)-scene4-wrapped-and-body.png")
                print("SHOT \(prefix)-scene4-wrapped-and-body caretHost=\(s4.caretRectHost)")
            }
        }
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
                        XCTAssertEqual(caret.height, 19, accuracy: 0.5)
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

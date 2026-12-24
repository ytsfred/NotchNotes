import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct CodeBlockRenderTests {
    private struct EditorHost {
        let scrollView: NSScrollView
        let textView: NativeTextView
        let window: NSWindow
    }

    private func makeEditor(
        markdown: String,
        theme: NotchTheme = .light,
        size: CGSize = CGSize(width: 440, height: 420)
    ) -> EditorHost {
        _ = NSApplication.shared
        var storageText = markdown
        let binding = Binding<String>(get: { storageText }, set: { storageText = $0 })
        let config = MarkdownEditorConfiguration(
            theme: theme.editorTheme,
            services: MarkdownEditorServices(syntaxHighlighter: theme.syntaxHighlighter),
            scrollers: .vertical,
            textInsets: TextInsets(horizontal: 20, vertical: 14)
        )
        let wrapper = NativeTextViewWrapper(
            text: binding,
            configuration: config,
            fontName: NSFont.systemFont(ofSize: NoteMetrics.body).fontName,
            fontSize: NoteMetrics.body,
            documentId: UUID().uuidString,
            isEditable: true
        )
        let host = NSHostingView(rootView: wrapper)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: theme.appearanceName)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        host.layoutSubtreeIfNeeded()

        func findTV(_ v: NSView) -> NativeTextView? {
            if let tv = v as? NativeTextView { return tv }
            for sub in v.subviews { if let m = findTV(sub) { return m } }
            return nil
        }
        let tv = findTV(host)!
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        tv.textLayoutManager?.ensureLayout(for: tv.textLayoutManager!.documentRange)
        return EditorHost(scrollView: tv.enclosingScrollView!, textView: tv, window: window)
    }

    private func captureBitmap(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func sampleSRGB(_ rep: NSBitmapImageRep, point: CGPoint, viewSize: CGSize) throws -> NSColor {
        let sx = CGFloat(rep.pixelsWide) / max(viewSize.width, 1)
        let sy = CGFloat(rep.pixelsHigh) / max(viewSize.height, 1)
        let px = min(max(Int((point.x * sx).rounded()), 0), rep.pixelsWide - 1)
        let py = min(max(Int((point.y * sy).rounded()), 0), rep.pixelsHigh - 1)
        return try #require(rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB))
    }

    private func colorDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let ca = a.usingColorSpace(.sRGB) ?? a
        let cb = b.usingColorSpace(.sRGB) ?? b
        return abs(ca.redComponent - cb.redComponent)
            + abs(ca.greenComponent - cb.greenComponent)
            + abs(ca.blueComponent - cb.blueComponent)
    }

    /// Finds all laid-out fragment frames belonging to the code block containing `substring`.
    private func codeBlockFragmentFrames(in textView: NativeTextView, containing substring: String) -> [CGRect] {
        guard let tlm = textView.textLayoutManager,
              let tcs = tlm.textContentManager as? NSTextContentStorage,
              let ts = textView.textStorage else { return [] }
        let ns = textView.string as NSString
        let needle = ns.range(of: substring)
        guard needle.location != NSNotFound else { return [] }
        let targetBg = textView.configuration.services.syntaxHighlighter.backgroundColor()
        var frames: [CGRect] = []
        var started = false
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
            let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
            let end = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.endLocation)
            guard start != NSNotFound, end > start else { return true }
            let bg = ts.attribute(.backgroundColor, at: start, effectiveRange: nil) as? NSColor
            let isCode = bg.map { colorDistance($0, targetBg) < 0.08 } ?? false
            if isCode {
                if !started && NSMaxRange(NSRange(location: start, length: end - start)) >= needle.location {
                    // May have missed earlier lines of same block; collect all contiguous code fragments containing needle
                }
                frames.append(frag.layoutFragmentFrame)
                started = true
            } else if started {
                if let last = frames.last, last.height > 0 {
                    // Check if we already passed needle
                    if start > needle.location { return false }
                    frames.removeAll()
                    started = false
                }
            }
            return true
        }
        return frames
    }

    @Test func multiLineCodeBlockWithBlankAndWrappedLinesHasNoInteriorHorizontalBordersOrNotches() throws {
        // Use a high-contrast border color on a light background so any interior horizontal seam
        // or corner cutout between lines is unambiguously detectable in pixel sampling.
        let markdown = """
        前言段落

        ```swift
        // line 1
        let longText = "这是一段故意写得很长的字符串用来触发代码块内部的自动折行渲染验证"

        func end() -> Int { 42 }
        ```

        后文段落
        """
        let host = makeEditor(markdown: markdown, theme: .light, size: CGSize(width: 440, height: 500))
        defer { host.window.contentView = nil }

        // Amplify border color visibility by keeping the real theme's distinct codeBlockBorder vs codeBackground
        let frames = codeBlockFragmentFrames(in: host.textView, containing: "longText")
        #expect(frames.count == 6, "Expected 6 fragments (open fence, comment, wrapped line, blank line, func line, close fence), got \(frames.count)")

        let rep = try captureBitmap(host.textView)
        let tvSize = host.textView.bounds.size
        let originX = host.textView.textContainerOrigin.x
        let originY = host.textView.textContainerOrigin.y
        let containerW = host.textView.textContainer!.size.width
        let clearX = originX + containerW - 24
        let renderedCodeBg = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + frames[1].midY), viewSize: tvSize)

        // 1. Check interior seams between EVERY consecutive pair of fragments in the code block:
        //    Along the right half (away from text), pixels across the seam must match renderedCodeBg
        //    with ZERO horizontal border stroke.
        for idx in 0..<(frames.count - 1) {
            let seamY = originY + frames[idx].maxY
            for dy in stride(from: CGFloat(-2.0), through: CGFloat(2.0), by: 0.5) {
                let c = try sampleSRGB(rep, point: CGPoint(x: clearX, y: seamY + dy), viewSize: tvSize)
                let dist = colorDistance(c, renderedCodeBg)
                #expect(
                    dist < 0.01,
                    "Detected interior horizontal border/seam between code fragment \(idx) and \(idx + 1) at y=\(seamY + dy) (dist=\(dist))"
                )
            }
            // Also check near the left edge (x = originX + 2.5, inside the 1pt border) across the seam:
            // If each line drew a 6pt rounded corner, (originX + 2.5, seamY) would be transparent instead of renderedCodeBg.
            let cornerProbe = try sampleSRGB(rep, point: CGPoint(x: originX + 2.5, y: seamY), viewSize: tvSize)
            #expect(
                colorDistance(cornerProbe, renderedCodeBg) < 0.02,
                "Detected rounded corner notch at left seam between fragment \(idx) and \(idx + 1) (color=\(cornerProbe))"
            )
        }

        // 2. Outer top-left corner (x = originX + 0.5, y = originY + frames.first!.minY + 0.5) MUST be rounded (transparent outside arc).
        let outerTopLeft = try sampleSRGB(
            rep,
            point: CGPoint(x: originX + 0.5, y: originY + frames.first!.minY + 0.5),
            viewSize: tvSize
        )
        #expect(outerTopLeft.alphaComponent < 0.05, "Top-left outer corner of code block should be rounded, not sharp")

        // 3. Outer bottom-left corner MUST also be rounded.
        let outerBottomLeft = try sampleSRGB(
            rep,
            point: CGPoint(x: originX + 0.5, y: originY + frames.last!.maxY - 0.5),
            viewSize: tvSize
        )
        #expect(outerBottomLeft.alphaComponent < 0.05, "Bottom-left outer corner of code block should be rounded, not sharp")

        // 4. Outer top and bottom borders exist at horizontal midpoint.
        let topBorder = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + frames.first!.minY + 0.5), viewSize: tvSize)
        let bottomBorder = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + frames.last!.maxY - 0.5), viewSize: tvSize)
        #expect(colorDistance(topBorder, renderedCodeBg) > 0.03, "Outer top border of code block missing")
        #expect(colorDistance(bottomBorder, renderedCodeBg) > 0.03, "Outer bottom border of code block missing")
    }

    @Test func singleLineCodeBlockAndScrolledHalfwayCodeBlockKeepCorrectContinuousEdges() throws {
        let lines = (1...20).map { "let line\($0) = \($0)" }.joined(separator: "\n")
        let markdown = """
        ```
        single()
        ```

        ```swift
        \(lines)
        ```
        """
        let host = makeEditor(markdown: markdown, theme: .light, size: CGSize(width: 440, height: 220))
        defer { host.window.contentView = nil }

        // Single-line code block (3 fragments: open, single(), close) has no interior seams.
        let singleFrames = codeBlockFragmentFrames(in: host.textView, containing: "single()")
        #expect(singleFrames.count == 3)
        let repTop = try captureBitmap(host.textView)
        let tvSize = host.textView.bounds.size
        let originX = host.textView.textContainerOrigin.x
        let originY = host.textView.textContainerOrigin.y
        let containerW = host.textView.textContainer!.size.width
        let clearX = originX + containerW - 24
        let renderedCodeBg = try sampleSRGB(repTop, point: CGPoint(x: clearX, y: originY + singleFrames[1].midY), viewSize: tvSize)

        for idx in 0..<(singleFrames.count - 1) {
            let seamY = originY + singleFrames[idx].maxY
            for dy in stride(from: CGFloat(-1.5), through: CGFloat(1.5), by: 0.5) {
                let c = try sampleSRGB(repTop, point: CGPoint(x: clearX, y: seamY + dy), viewSize: tvSize)
                #expect(colorDistance(c, renderedCodeBg) < 0.01, "Single-line code block has interior seam at fragment \(idx) y=\(seamY + dy)")
            }
            let notch = try sampleSRGB(repTop, point: CGPoint(x: originX + 2.5, y: seamY), viewSize: tvSize)
            #expect(colorDistance(notch, renderedCodeBg) < 0.02, "Single-line code block has corner notch at seam \(idx)")
        }

        // Scroll halfway into the 20-line code block so its top fence is scrolled off-screen.
        let tallFrames = codeBlockFragmentFrames(in: host.textView, containing: "let line10")
        #expect(tallFrames.count == 22)
        let midFrame = tallFrames[10]
        let scrollY = originY + midFrame.minY
        host.scrollView.contentView.scroll(to: NSPoint(x: 0, y: scrollY))
        host.scrollView.reflectScrolledClipView(host.scrollView.contentView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Capture visible scrollView content: the topmost visible fragment (line 10) is a middle line,
        // so its top-left corner at x = originX + 2.5, y = 1.0 MUST stay filled with renderedCodeBg (NOT rounded!).
        let repScrolled = try captureBitmap(host.scrollView.contentView)
        let clipSize = host.scrollView.contentView.bounds.size
        let topVisibleEdge = try sampleSRGB(repScrolled, point: CGPoint(x: originX + 2.5, y: 1.0), viewSize: clipSize)
        #expect(
            colorDistance(topVisibleEdge, renderedCodeBg) < 0.02,
            "Middle line scrolled to top of viewport must not draw rounded top corners (color=\(topVisibleEdge))"
        )
    }

    // MARK: - Edit-path verification helpers

    private func tokenizedCodeBlockFragmentFrames(
        in textView: NativeTextView,
        containing substring: String
    ) -> [CGRect] {
        guard let tlm = textView.textLayoutManager,
              let tcs = tlm.textContentManager as? NSTextContentStorage else { return [] }
        let ns = textView.string as NSString
        let needle = ns.range(of: substring)
        guard needle.location != NSNotFound else { return [] }
        let codeTokens = MarkdownTokenizer.parseTokens(in: textView.string).filter { $0.kind == .codeBlock }
        guard let block = codeTokens.first(where: { NSIntersectionRange($0.range, needle).length > 0 }) else {
            return []
        }
        tlm.ensureLayout(for: tlm.documentRange)
        var frames: [CGRect] = []
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { frag in
            let start = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.location)
            let end = tcs.offset(from: tcs.documentRange.location, to: frag.rangeInElement.endLocation)
            guard start != NSNotFound, end > start else { return true }
            let fragRange = NSRange(location: start, length: end - start)
            if NSIntersectionRange(fragRange, block.range).length > 0 {
                frames.append(frag.layoutFragmentFrame)
            }
            return true
        }
        return frames
    }

    private func assertContinuousCodeBlock(
        in textView: NativeTextView,
        containing substring: String,
        label: String
    ) throws {
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        textView.textLayoutManager?.ensureLayout(for: textView.textLayoutManager!.documentRange)
        let frames = tokenizedCodeBlockFragmentFrames(in: textView, containing: substring)
        try #require(frames.count >= 2, "[\(label)] Expected >= 2 fragments for block containing '\(substring)', got \(frames.count)")

        let rep = try captureBitmap(textView)
        let tvSize = textView.bounds.size
        let originX = textView.textContainerOrigin.x
        let originY = textView.textContainerOrigin.y
        let containerW = textView.textContainer!.size.width
        let clearX = originX + containerW - 24
        let midIdx = min(1, frames.count - 1)
        let renderedCodeBg = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + frames[midIdx].midY), viewSize: tvSize)

        // 1. No interior horizontal borders or left/right corner notches between consecutive fragments.
        for idx in 0..<(frames.count - 1) {
            let seamY = originY + frames[idx].maxY
            for dy in stride(from: CGFloat(-2.0), through: CGFloat(2.0), by: 0.5) {
                let c = try sampleSRGB(rep, point: CGPoint(x: clearX, y: seamY + dy), viewSize: tvSize)
                let dist = colorDistance(c, renderedCodeBg)
                #expect(
                    dist < 0.01,
                    "[\(label)] Interior horizontal seam/border between fragment \(idx) and \(idx + 1) at y=\(seamY + dy) (dist=\(dist))"
                )
            }
            let leftNotch = try sampleSRGB(rep, point: CGPoint(x: originX + 2.5, y: seamY), viewSize: tvSize)
            #expect(
                colorDistance(leftNotch, renderedCodeBg) < 0.02,
                "[\(label)] Left corner notch at seam \(idx) (color=\(leftNotch))"
            )
            let rightNotch = try sampleSRGB(rep, point: CGPoint(x: originX + containerW - 2.5, y: seamY), viewSize: tvSize)
            #expect(
                colorDistance(rightNotch, renderedCodeBg) < 0.02,
                "[\(label)] Right corner notch at seam \(idx) (color=\(rightNotch))"
            )
        }

        // 2. All four outer corners are rounded (transparent outside corner arc).
        let first = frames.first!
        let last = frames.last!
        let outerCorners: [(String, CGPoint)] = [
            ("top-left", CGPoint(x: originX + 0.5, y: originY + first.minY + 0.5)),
            ("top-right", CGPoint(x: originX + containerW - 0.5, y: originY + first.minY + 0.5)),
            ("bottom-left", CGPoint(x: originX + 0.5, y: originY + last.maxY - 0.5)),
            ("bottom-right", CGPoint(x: originX + containerW - 0.5, y: originY + last.maxY - 0.5))
        ]
        for (cornerName, pt) in outerCorners {
            let c = try sampleSRGB(rep, point: pt, viewSize: tvSize)
            #expect(
                c.alphaComponent < 0.05,
                "[\(label)] Outer \(cornerName) corner is not rounded (alpha=\(c.alphaComponent), color=\(c))"
            )
        }

        // 3. Outer top border and outer bottom border are both drawn.
        let topBorder = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + first.minY + 0.5), viewSize: tvSize)
        let bottomBorder = try sampleSRGB(rep, point: CGPoint(x: clearX, y: originY + last.maxY - 0.5), viewSize: tvSize)
        #expect(
            colorDistance(topBorder, renderedCodeBg) > 0.03,
            "[\(label)] Outer top border missing (topBorder=\(topBorder), bg=\(renderedCodeBg))"
        )
        #expect(
            colorDistance(bottomBorder, renderedCodeBg) > 0.03,
            "[\(label)] Outer bottom border missing (bottomBorder=\(bottomBorder), bg=\(renderedCodeBg))"
        )
    }

    private func performEdit(in textView: NativeTextView, _ edit: () -> Void) {
        textView.undoManager?.beginUndoGrouping()
        edit()
        textView.undoManager?.endUndoGrouping()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
    }

    @Test func editingAboveCodeBlockAndUndoRedoPreservesContinuousCard() throws {
        // Place two paragraphs above the code block so editing paragraph 1 does NOT
        // include the code block in `nextParagraph` during incremental restyling.
        let markdown = """
        第一段引言文字

        第二段隔开正文

        ```swift
        let alpha = 1
        let beta = 2
        let gamma = 3
        let delta = 4
        ```

        尾段正文
        """
        let host = makeEditor(markdown: markdown, theme: .light, size: CGSize(width: 440, height: 520))
        defer { host.window.contentView = nil }
        let tv = host.textView
        tv.allowsUndo = true

        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:initial")

        // 1. Insert several characters in paragraph 1 above the code block.
        performEdit(in: tv) {
            let loc = (tv.string as NSString).range(of: "第一段引言文字").location + 3
            tv.setSelectedRange(NSRange(location: loc, length: 0))
            tv.insertText("新增五个字", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:insert-chars")

        // 2. Insert a whole new line in paragraph 1 above the code block.
        performEdit(in: tv) {
            let loc = (tv.string as NSString).range(of: "引言文字").location
            tv.setSelectedRange(NSRange(location: loc, length: 0))
            tv.insertText("\n上方新插入一整行内容", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:insert-line")

        // 3. Delete several characters above the code block.
        performEdit(in: tv) {
            let range = (tv.string as NSString).range(of: "上方新插入")
            tv.setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
            for _ in 0..<5 {
                tv.deleteBackward(nil)
            }
        }
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:delete-chars")

        // 4. Undo and Redo.
        tv.undoManager?.undo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:after-undo-1")

        tv.undoManager?.undo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:after-undo-2")

        tv.undoManager?.redo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tv, containing: "let alpha", label: "above:after-redo")
    }

    @Test func editingInsideCodeBlockAndUndoRedoPreservesContinuousCard() throws {
        let markdown = """
        说明段落

        ```swift
        let row1 = 1
        let row2 = 2
        let row3 = 3
        let row4 = 4
        let row5 = 5
        ```

        结束段落
        """
        let host = makeEditor(markdown: markdown, theme: .light, size: CGSize(width: 440, height: 520))
        defer { host.window.contentView = nil }
        let tv = host.textView
        tv.allowsUndo = true

        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:initial")

        // 1. Add a line in the middle of the code block.
        performEdit(in: tv) {
            let r = (tv.string as NSString).range(of: "let row2 = 2")
            tv.setSelectedRange(NSRange(location: NSMaxRange(r), length: 0))
            tv.insertText("\nlet rowMid = 25", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:add-mid-line")

        // 2. Delete a line in the middle of the code block.
        performEdit(in: tv) {
            let r = (tv.string as NSString).range(of: "let row3 = 3\n")
            tv.setSelectedRange(r)
            tv.deleteBackward(nil)
        }
        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:delete-mid-line")

        // 3. Type right before the last (closing fence) line.
        performEdit(in: tv) {
            let r = (tv.string as NSString).range(of: "let row5 = 5")
            tv.setSelectedRange(NSRange(location: NSMaxRange(r), length: 0))
            tv.insertText(" + 10\nlet row6 = 6", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:type-before-last-line")

        // 4. Undo and Redo.
        tv.undoManager?.undo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:undo")

        tv.undoManager?.redo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tv, containing: "let row1", label: "inside:redo")
    }

    @Test func stackedCodeBlocksBlankLineAndImmediatelyAdjacentStayIndependentAfterEdits() throws {
        // Case A: Two code blocks separated by a single blank line.
        let markdownWithBlank = """
        ```swift
        let firstA = 1
        let firstB = 2
        ```

        ```swift
        let secondA = 10
        let secondB = 20
        let secondC = 30
        ```
        """
        let hostBlank = makeEditor(markdown: markdownWithBlank, theme: .light, size: CGSize(width: 440, height: 520))
        defer { hostBlank.window.contentView = nil }
        let tvBlank = hostBlank.textView
        tvBlank.allowsUndo = true

        try assertContinuousCodeBlock(in: tvBlank, containing: "let firstA", label: "stacked-blank:b1-initial")
        try assertContinuousCodeBlock(in: tvBlank, containing: "let secondA", label: "stacked-blank:b2-initial")

        performEdit(in: tvBlank) {
            let r = (tvBlank.string as NSString).range(of: "let firstA = 1")
            tvBlank.setSelectedRange(NSRange(location: NSMaxRange(r), length: 0))
            tvBlank.insertText("\nlet firstExtra = 99", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tvBlank, containing: "let firstA", label: "stacked-blank:b1-after-edit")
        try assertContinuousCodeBlock(in: tvBlank, containing: "let secondA", label: "stacked-blank:b2-after-edit")

        tvBlank.undoManager?.undo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tvBlank, containing: "let firstA", label: "stacked-blank:b1-undo")
        try assertContinuousCodeBlock(in: tvBlank, containing: "let secondA", label: "stacked-blank:b2-undo")

        tvBlank.undoManager?.redo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tvBlank, containing: "let firstA", label: "stacked-blank:b1-redo")
        try assertContinuousCodeBlock(in: tvBlank, containing: "let secondA", label: "stacked-blank:b2-redo")

        // Case B: Two code blocks immediately adjacent with ZERO blank line between them.
        let markdownAdjacent = """
        ```swift
        let adjFirst1 = 1
        let adjFirst2 = 2
        ```
        ```swift
        let adjSecond1 = 10
        let adjSecond2 = 20
        let adjSecond3 = 30
        ```
        """
        let hostAdj = makeEditor(markdown: markdownAdjacent, theme: .light, size: CGSize(width: 440, height: 520))
        defer { hostAdj.window.contentView = nil }
        let tvAdj = hostAdj.textView
        tvAdj.allowsUndo = true

        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjFirst1", label: "stacked-adjacent:b1-initial")
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjSecond1", label: "stacked-adjacent:b2-initial")

        performEdit(in: tvAdj) {
            let r = (tvAdj.string as NSString).range(of: "let adjFirst1 = 1")
            tvAdj.setSelectedRange(NSRange(location: NSMaxRange(r), length: 0))
            tvAdj.insertText(" + 5\nlet adjInserted = 3", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjFirst1", label: "stacked-adjacent:b1-after-edit")
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjSecond1", label: "stacked-adjacent:b2-after-edit")

        tvAdj.undoManager?.undo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjFirst1", label: "stacked-adjacent:b1-undo")
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjSecond1", label: "stacked-adjacent:b2-undo")

        tvAdj.undoManager?.redo()
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjFirst1", label: "stacked-adjacent:b1-redo")
        try assertContinuousCodeBlock(in: tvAdj, containing: "let adjSecond1", label: "stacked-adjacent:b2-redo")
    }
}

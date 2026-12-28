import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct BatchCOptimizationTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Module 2: Frosted Rest Overlay

    @Test func restOverlayUsesFrostedVisualEffectBackdrop() {
        _ = NSApplication.shared
        var now = Date(timeIntervalSince1970: 10_000)
        let timer = FocusTimer(now: { now }, chime: {})
        timer.start()
        now += 25 * 60
        timer.refresh()
        defer { timer.stop() }

        let size = CGSize(width: 640, height: 420)
        let host = NSHostingView(
            rootView: RestOverlayView(timer: timer, strings: AppStrings(language: .chinese))
                .frame(width: size.width, height: size.height)
        )
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        func findVisualEffectView(_ view: NSView) -> NSVisualEffectView? {
            if let v = view as? NSVisualEffectView { return v }
            for sub in view.subviews {
                if let found = findVisualEffectView(sub) { return found }
            }
            return nil
        }

        let backdrop = findVisualEffectView(host)
        #expect(backdrop != nil, "RestOverlayView should include a frosted NSVisualEffectView backdrop")
        #expect(backdrop?.blendingMode == .behindWindow)
        #expect(backdrop?.state == .active)
    }

    // MARK: - Module 3: Offscreen Snapshot Single-Pass, Cache Idle Trim & Scoped Markdown Styling

    private final class CountingSyntaxHighlighter: SyntaxHighlighter, @unchecked Sendable {
        private let lock = NSLock()
        private var _highlightCallCount = 0

        var highlightCallCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return _highlightCallCount
        }

        var appearanceDidChangeNotification: Notification.Name? { nil }

        func codeFont(size: CGFloat) -> NSFont {
            NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }

        func backgroundColor() -> NSColor {
            NSColor.black.withAlphaComponent(0.1)
        }

        func highlight(code: String, language: String?) -> NSAttributedString? {
            lock.lock()
            _highlightCallCount += 1
            lock.unlock()
            return NSAttributedString(string: code, attributes: [.foregroundColor: NSColor.textColor])
        }
    }

    @Test func offscreenRendererStylesCodeBlockOnlyOnceWhenSelectedRangeLandsInsideToken() throws {
        _ = NSApplication.shared
        let spy = CountingSyntaxHighlighter()
        var config = MarkdownEditorConfiguration.default
        config.services = MarkdownEditorServices(syntaxHighlighter: spy)

        let renderer = MarkdownOffscreenRenderer()
        let text = "Intro line\n\n```swift\nlet answer = 42\n```\n\nTrailing line"
        // Caret lands inside the fenced code block so selection change would trigger restyle if delegate stayed attached.
        let image = renderer.renderSnapshot(
            text: text,
            documentId: "offscreen-single-pass",
            configuration: config,
            fontName: NSFont.systemFont(ofSize: 15).fontName,
            fontSize: 15,
            size: CGSize(width: 420, height: 240),
            scale: 2,
            appearance: NSAppearance(named: .darkAqua),
            scrollY: 0,
            selectedRange: NSRange(location: 24, length: 0)
        )
        #expect(image != nil)
        #expect(
            spy.highlightCallCount == 1,
            "Offscreen render highlighted code block \(spy.highlightCallCount) times instead of 1 (duplicate pre-rebuild selection restyle)"
        )
    }

    @Test func notePageSnapshotCacheTrimForIdleEvictsOldestEntriesAndKeepsMostRecent() {
        let cache = NotePageSnapshotCache()
        let dummy = NSImage(size: NSSize(width: 10, height: 10))
        let keys: [NotePageSnapshotKey] = (0..<10).map { idx in
            NotePageSnapshotKey(
                page: .note(UUID()),
                contentFingerprint: idx,
                widthPx: 400,
                heightPx: 300,
                scaleBucket: 200,
                theme: .dark,
                fontStyle: .system,
                language: .chinese,
                isPinned: false,
                scrollYBucket: 0,
                selectionLocation: 0,
                selectionLength: 0,
                imageStoreVersion: 0
            )
        }

        for key in keys {
            cache.storeSnapshot(dummy, for: key)
        }
        // Touch key 0 so it becomes the most recently accessed entry.
        #expect(cache.cachedSnapshot(for: keys[0]) != nil)

        cache.trimForIdle(keepCount: 4)

        #expect(cache.cachedSnapshot(for: keys[0]) != nil)
        #expect(cache.cachedSnapshot(for: keys[7]) != nil)
        #expect(cache.cachedSnapshot(for: keys[8]) != nil)
        #expect(cache.cachedSnapshot(for: keys[9]) != nil)
        for evictedIdx in 1...6 {
            #expect(cache.cachedSnapshot(for: keys[evictedIdx]) == nil, "Expected older entry \(evictedIdx) to be evicted on idle trim")
        }
    }

    @Test func markdownStylerScopedRangesSkipsUntouchedHeadingsCodeBlocksAndEmphasis() {
        let spy = CountingSyntaxHighlighter()
        var config = MarkdownEditorConfiguration.default
        config.services = MarkdownEditorServices(syntaxHighlighter: spy)

        var lines: [String] = [
            "# Top Heading",
            "Top **bold** and *italic* and ~~strike~~ and ==highlight== and `inline`.",
            "A [link](https://example.com) and [[WikiNote]].",
            "```swift",
            "let topValue = 123",
            "```"
        ]
        for idx in 1...120 {
            lines.append("Filler paragraph \(idx) with **bold\(idx)** text.")
        }
        let tailParagraph = "Tail paragraph with **active** emphasis."
        lines.append(tailParagraph)
        let fullText = lines.joined(separator: "\n")
        let nsFull = fullText as NSString
        let tailRange = nsFull.range(of: tailParagraph)
        #expect(tailRange.location != NSNotFound)

        let scoped = MarkdownStyler.styleAttributes(
            text: fullText,
            fontName: NSFont.systemFont(ofSize: 15).fontName,
            fontSize: 15,
            caretLocation: tailRange.location + 2,
            activeTokenIndices: [],
            scopedRanges: [tailRange],
            configuration: config
        )

        #expect(
            spy.highlightCallCount == 0,
            "Scoped restyle of tail paragraph highlighted untouched top code block \(spy.highlightCallCount) times"
        )
        let outOfScope = scoped.filter { NSIntersectionRange($0.range, tailRange).length == 0 }
        #expect(
            outOfScope.isEmpty,
            "Scoped restyle emitted \(outOfScope.count) out-of-scope styled ranges outside the edited paragraph"
        )
        #expect(scoped.contains { NSIntersectionRange($0.range, tailRange).length > 0 })

        // Full-document restyle (scopedRanges: nil) must still highlight the top code block normally.
        let full = MarkdownStyler.styleAttributes(
            text: fullText,
            fontName: NSFont.systemFont(ofSize: 15).fontName,
            fontSize: 15,
            caretLocation: tailRange.location + 2,
            activeTokenIndices: [],
            scopedRanges: nil,
            configuration: config
        )
        #expect(spy.highlightCallCount == 1)
        #expect(full.contains { $0.range.location == 0 })
    }

    @Test func wikiLinkServiceFastPathsPlainTextAndPreservesWikiLinks() {
        let plain = "普通笔记正文，没有双括号链接，包含 [普通链接](https://example.com) 和单括号 [a]。"
        let displayPlain = WikiLinkService.makeDisplayState(from: plain)
        #expect(displayPlain.display == plain)
        #expect(displayPlain.metadata.isEmpty)

        let storagePlain = WikiLinkService.makeStorageState(from: plain, existingMetadata: [:], textStorage: nil)
        #expect(storagePlain.storage == plain)
        #expect(storagePlain.metadata.isEmpty)

        let withWiki = "前置 [[项目计划|id-42]] 后置"
        let displayWiki = WikiLinkService.makeDisplayState(from: withWiki)
        #expect(displayWiki.display == "前置 [[项目计划]] 后置")
        #expect(displayWiki.metadata.values.first?.id == "id-42")
        let storageWiki = WikiLinkService.makeStorageState(
            from: displayWiki.display,
            existingMetadata: displayWiki.metadata,
            textStorage: nil
        )
        #expect(storageWiki.storage == withWiki)
    }
}

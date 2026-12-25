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

    // MARK: - Module 1: GoalStore stat Fast-Path, GoalPageView Layout Pruning & Smooth Tear Slip

    @Test func goalStoreSkipsRedundantDiskDecodeWhenArchiveStatUnchangedAndAdoptsExternalEdits() throws {
        let dir = try makeTempDir("BatchCGoalStat")
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = GoalStore(baseDirectoryURL: dir, nowProvider: { now })
        _ = store.appendTodo(text: "第一条待办")
        #expect(store.persistNow())
        _ = store.handlePanelOpening(now: now)
        let baselineDecodes = store.diskArchiveDecodeCount

        // Repeated panel opens on an unchanged goal.json must hit stat fast-path with 0 JSON decodes!
        for _ in 0..<5 {
            _ = store.handlePanelOpening(now: now)
        }
        #expect(
            store.diskArchiveDecodeCount == baselineDecodes,
            "Unchanged goal.json triggered \(store.diskArchiveDecodeCount - baselineDecodes) redundant disk reads/decodes"
        )

        // External write to goal.json (changing size/content) must still be detected and adopted cleanly.
        let externalTodo = GoalTodoItem(text: "外部同步来的新待办")
        let externalState = PersistedGoalState(
            todos: [externalTodo],
            lastOpenedDay: GoalStore.localDayKey(for: now),
            lastCleanupDay: GoalStore.localDayKey(for: now),
            updatedAt: now.addingTimeInterval(5)
        )
        let data = try JSONEncoder().encode(externalState)
        try data.write(to: store.fileURL, options: .atomic)

        _ = store.handlePanelOpening(now: now)
        #expect(store.diskArchiveDecodeCount > baselineDecodes)
        #expect(store.undoneTodos.map(\.text) == ["外部同步来的新待办"])
    }

    @Test func todayTearAnimationFadesSlipOpacitySmoothlyWithoutHardFramePop() {
        let cfg = TodayTearAnimationConfig.default

        let atDelayStart = cfg.sampleTear(elapsed: cfg.slipUnrollDelay)
        #expect(atDelayStart.slipOpacity == 0, "At exact slipUnrollDelay, slipOpacity must start at 0 instead of popping to 1")

        let midFade = cfg.sampleTear(elapsed: cfg.slipUnrollDelay + 0.03)
        #expect(midFade.slipOpacity > 0.2 && midFade.slipOpacity < 0.8, "Mid-fade slipOpacity should interpolate smoothly, got \(midFade.slipOpacity)")

        let settled = cfg.sampleTear(elapsed: 0.22)
        #expect(settled.slipOpacity == 1.0)
    }

    @Test func goalRowTextViewSkipsRedundantEnsureLayoutOnUnchangedSwiftUIUpdates() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchCGoalRowLayout")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchCGoalRowLayout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "头一件")
        _ = goalStore.appendTodo(text: "第二件")
        goalStore.flush()

        let settings = AppSettingsStore(defaults: defaults, systemAppearanceIsDark: true)
        let drawerState = DrawerState()
        drawerState.isExpanded = true
        drawerState.revealProgress = 1
        drawerState.isShowingGoalPage = true

        let size = CGSize(width: 480, height: 340)
        let host = NSHostingView(
            rootView: GoalPageView(
                goalStore: goalStore,
                settingsStore: settings,
                drawerState: drawerState,
                size: size
            )
            .frame(width: size.width, height: size.height)
            .notchTheme(.dark)
        )
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))

        func findGoalTextViews(_ v: NSView) -> [GoalRowNSTextView] {
            var res: [GoalRowNSTextView] = []
            if let tv = v as? GoalRowNSTextView { res.append(tv) }
            for sub in v.subviews { res.append(contentsOf: findGoalTextViews(sub)) }
            return res
        }
        let rows = findGoalTextViews(host)
        #expect(rows.count >= 2)
        let beforeTotal = rows.reduce(0) { $0 + $1.measureUsedSizeCount }

        // Trigger unrelated DrawerState changes (like highlightedNoteID) 5 times -> no text/font/width changed!
        for _ in 0..<5 {
            drawerState.highlightedNoteID = UUID()
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let afterTotal = rows.reduce(0) { $0 + $1.measureUsedSizeCount }
        #expect(
            afterTotal == beforeTotal,
            "Unrelated GoalPageView refreshes triggered \(afterTotal - beforeTotal) redundant measureUsedSize/ensureLayout calls"
        )
    }

    // MARK: - Module 2: Print Adaptive Duration, Fast-Forward & Frosted Rest Overlay

    @Test func printFeedMotionAdaptiveDurationShortensShortNotesAndSupportsFastForwardToTear() {
        var short = PrintFeedMotion(paperHeight: 140, reduceMotion: false, adaptiveDuration: true)
        let tall = PrintFeedMotion(paperHeight: 460, reduceMotion: false, adaptiveDuration: true)
        let legacy = PrintFeedMotion(paperHeight: 140, reduceMotion: false)

        #expect(short.effectiveFeedDuration >= 1.0 && short.effectiveFeedDuration < 1.5)
        #expect(tall.effectiveFeedDuration > short.effectiveFeedDuration && tall.effectiveFeedDuration <= 2.2)
        #expect(legacy.effectiveFeedDuration == PrintFeedMotion.feedDuration)

        short.start()
        short.step(dt: 0.05)
        #expect(short.phase == .feeding)
        #expect(short.feedProgress < 1.0)

        let jumped = short.fastForwardToTear()
        #expect(jumped)
        #expect(short.phase == .tearing)
        #expect(short.feedProgress == 1.0)
        #expect(short.elapsedInPhase == 0)
        #expect(!short.isClippingTopEdge)
        #expect(!short.isSlotExpanded)

        // Calling again once already tearing must be a no-op.
        let secondJump = short.fastForwardToTear()
        #expect(!secondJump)
    }

    @Test func printPreviewFastForwardJumpsActiveFeedToTearingAndRetractsSlot() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("BatchCPrintFastForward")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.BatchCPrintFastForward.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettingsStore(defaults: defaults, systemAppearanceIsDark: true)
        let imageStore = LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images"))
        let controller = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            allowsKeyFocus: false,
            reduceMotionProvider: { false }
        )
        defer { controller.dismiss(animated: false) }

        let display = DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: -22000, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: -22000, y: 40, width: 1512, height: 910),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true
        )
        controller.present(markdown: "一句话短便签", on: display, initialDelay: 10)
        controller.startMotionForTesting()

        #expect(controller.motion?.phase == .feeding)
        #expect((controller.motion?.effectiveFeedDuration ?? 99) < 1.8)

        let didFastForward = controller.fastForwardFeedIfNeeded()
        #expect(didFastForward)
        #expect(controller.motion?.phase == .tearing)
        #expect(controller.motion?.feedProgress == 1.0)
        #expect(!controller.fastForwardFeedIfNeeded())
    }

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

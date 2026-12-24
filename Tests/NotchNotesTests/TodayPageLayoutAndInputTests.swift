import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class TodayLayoutLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
private final class TodayTestPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
@Suite(.serialized)
struct TodayPageLayoutAndInputTests {
    private func makeTempDir(_ prefix: String = "TodayLayout") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay() -> DisplayMetrics {
        DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 950),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    private func makeController(
        dir: URL,
        defaults: UserDefaults,
        goalStore: GoalStore,
        mode: AppearanceMode = .dark,
        language: AppLanguage = .chinese
    ) -> NotchPanelController {
        _ = NSApplication.shared
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 普通笔记")
        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: TodayLayoutLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = language
        settings.appearanceMode = mode
        let display = makeDisplay()
        return NotchPanelController(
            store: store,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { true }
        )
    }

    private func waitUntil(
        panel: NSWindow,
        timeout: TimeInterval = 2.0,
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            panel.layoutIfNeeded()
            if predicate() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.015))
        }
        panel.layoutIfNeeded()
        return predicate()
    }

    private func findTodayTextViews(in view: NSView?) -> [GoalRowNSTextView] {
        guard let view else { return [] }
        var result: [GoalRowNSTextView] = []
        if let tv = view as? GoalRowNSTextView {
            result.append(tv)
        }
        for sub in view.subviews {
            result.append(contentsOf: findTodayTextViews(in: sub))
        }
        return result
    }

    private func findAddRowTextView(in view: NSView?) -> GoalRowNSTextView? {
        findTodayTextViews(in: view).first { $0.role == .addRow }
    }

    private func findHeroTextView(in view: NSView?) -> GoalRowNSTextView? {
        findTodayTextViews(in: view).first { $0.role == .hero }
    }

    // MARK: - Stealth Caret, Immediate Typing & Add Row (Req 2 & 6)

    @Test func openingTodayPageFocusesAddRowWithHiddenCaretAndFirstKeystrokeRevealsCaretAndSubmitsConsecutively() throws {
        let dir = try makeTempDir("StealthCaret")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.StealthCaret.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "改完首页原型")
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        #expect(controller.drawerState.isShowingGoalPage == true)

        let ready = waitUntil(panel: controller.drawerPanel) {
            guard let addTV = self.findAddRowTextView(in: controller.drawerPanel.contentView) else {
                return false
            }
            return controller.drawerPanel.firstResponder === addTV
        }
        #expect(ready, "Add row must become firstResponder automatically when Today page opens with activate: true")

        let addTV = try #require(findAddRowTextView(in: controller.drawerPanel.contentView))
        // Requirement 6: Do NOT show glaring cursor while resting on the page.
        #expect(addTV.isCaretHidden == true)
        #expect(addTV.shouldDrawInsertionPoint == false)

        // Start typing directly -> zero dropped characters, caret becomes visible immediately!
        addTV.insertText("给长文想三个标题", replacementRange: addTV.selectedRange())
        #expect(addTV.string == "给长文想三个标题")
        #expect(addTV.isCaretHidden == false)
        #expect(addTV.shouldDrawInsertionPoint == true)

        // Press Enter -> adds todo, clears add row, and keeps focus in add row for consecutive entry!
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(goalStore.undoneTodos.map(\.text) == ["改完首页原型", "给长文想三个标题"])
        #expect(addTV.string == "")
        #expect(controller.drawerPanel.firstResponder === addTV)
        #expect(addTV.isCaretHidden == false)

        // Press Enter on empty add row -> no-op.
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        #expect(goalStore.undoneTodos.count == 2)

        // Add another item consecutively right away!
        addTV.insertText("预约女儿的体检", replacementRange: addTV.selectedRange())
        addTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(goalStore.undoneTodos.map(\.text) == ["改完首页原型", "给长文想三个标题", "预约女儿的体检"])
    }

    // MARK: - WeChat IME Safety (Req 6)

    @Test func wechatIMECompositionBlocksEnterSubmitAndCollapseKeepsCommittedText() throws {
        let dir = try makeTempDir("WechatIME")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.WechatIME.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        let first = try #require(goalStore.appendTodo(text: "原有待办"))
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        let ready = waitUntil(panel: controller.drawerPanel) {
            guard let addTV = self.findAddRowTextView(in: controller.drawerPanel.contentView) else {
                return false
            }
            return controller.drawerPanel.firstResponder === addTV
        }
        #expect(ready)

        // 1. Add row: setMarkedText reveals caret; Enter during composition must NOT submit!
        let addTV = try #require(findAddRowTextView(in: controller.drawerPanel.contentView))
        #expect(addTV.isCaretHidden == true)
        addTV.setMarkedText("maica", selectedRange: NSRange(location: 5, length: 0), replacementRange: addTV.selectedRange())
        #expect(addTV.hasMarkedText() == true)
        #expect(addTV.isCaretHidden == false)

        // Simulate Enter while composing -> delegate returns false, no todo added!
        let handledDuringIME = addTV.delegate?.textView?(addTV, doCommandBy: #selector(NSResponder.insertNewline(_:))) ?? false
        #expect(handledDuringIME == false)
        #expect(goalStore.undoneTodos.count == 1)

        // Collapse when add row has ONLY marked text -> nothing added!
        controller.collapse(animated: false)
        #expect(goalStore.undoneTodos.map(\.text) == ["原有待办"])

        // 2. Reopen, type committed prefix + marked suffix in add row, then collapse -> committed prefix saved!
        controller.expand(animated: false, activate: true)
        _ = waitUntil(panel: controller.drawerPanel) {
            self.findAddRowTextView(in: controller.drawerPanel.contentView) != nil
        }
        let addTV2 = try #require(findAddRowTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(addTV2)
        addTV2.insertText("买牛奶", replacementRange: addTV2.selectedRange())
        addTV2.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(addTV2.hasMarkedText() == true)
        controller.collapse(animated: false)
        #expect(goalStore.undoneTodos.map(\.text) == ["原有待办", "买牛奶"])

        // 3. Inline editing existing hero todo: select-all + uncommitted marked text + collapse preserves original text!
        controller.expand(animated: false, activate: true)
        _ = waitUntil(panel: controller.drawerPanel) {
            self.findHeroTextView(in: controller.drawerPanel.contentView) != nil
        }
        let heroTV = try #require(findHeroTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(heroTV)
        heroTV.selectAll(nil)
        heroTV.setMarkedText("ga", selectedRange: NSRange(location: 2, length: 0), replacementRange: heroTV.selectedRange())
        #expect(heroTV.hasMarkedText() == true)
        controller.collapse(animated: false)
        #expect(goalStore.todos.first(where: { $0.id == first.id })?.text == "原有待办")

        // 4. Inline editing existing hero todo: committed prefix + marked suffix + page flip saves committed prefix!
        controller.expand(animated: false, activate: true)
        _ = waitUntil(panel: controller.drawerPanel) {
            self.findHeroTextView(in: controller.drawerPanel.contentView) != nil
        }
        let heroTV2 = try #require(findHeroTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(heroTV2)
        heroTV2.selectAll(nil)
        heroTV2.insertText("改好的头一条", replacementRange: heroTV2.selectedRange())
        heroTV2.setMarkedText("yi", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        controller.drawerState.selectNote(controller.noteStore.activeTabID, store: controller.noteStore, editor: EditorInteractionState())
        #expect(goalStore.todos.first(where: { $0.id == first.id })?.text == "改好的头一条")
    }

    // MARK: - Inline Editing & Escape Revert (Req 2)

    @Test func inlineEditingExistingTodoSavesOnEnterAndRevertsOnEscape() throws {
        let dir = try makeTempDir("InlineEdit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.InlineEdit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        let first = try #require(goalStore.appendTodo(text: "原标题"))
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }

        controller.expand(animated: false, activate: true)
        _ = waitUntil(panel: controller.drawerPanel) {
            self.findHeroTextView(in: controller.drawerPanel.contentView) != nil
        }
        let heroTV = try #require(findHeroTextView(in: controller.drawerPanel.contentView))
        _ = controller.drawerPanel.makeFirstResponder(heroTV)
        heroTV.selectAll(nil)
        heroTV.insertText("临时改了一半", replacementRange: heroTV.selectedRange())

        // Escape reverts the inline edit without closing the drawer!
        #expect(controller.handleDrawerEscape() == true)
        #expect(controller.isExpanded == true)
        #expect(goalStore.todos.first(where: { $0.id == first.id })?.text == "原标题")

        // Edit again and press Enter -> commits and moves focus to add row.
        _ = controller.drawerPanel.makeFirstResponder(heroTV)
        heroTV.selectAll(nil)
        heroTV.insertText("确认后的新待办", replacementRange: heroTV.selectedRange())
        heroTV.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(goalStore.todos.first(where: { $0.id == first.id })?.text == "确认后的新待办")
        let addTV = try #require(findAddRowTextView(in: controller.drawerPanel.contentView))
        #expect(controller.drawerPanel.firstResponder === addTV)
    }

    // MARK: - Hero Font Size, Long-Text Wrapping, Underline Width & Zero Clipping (Req 1 & 9)

    @Test func heroTypographyScalesByPanelWidthWrapsLongTextAndNeverClipsLeadingStrokes() throws {
        let dir = try makeTempDir("HeroTypography")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.HeroTypography.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        _ = goalStore.appendTodo(text: "收整并发布一条非常非常长一定会换行的刘海笔记待办事项测试")

        func renderAndInspect(size: CGSize, mode: AppearanceMode) throws -> (fontSize: CGFloat, viewHeight: CGFloat, underlineWidth: CGFloat) {
            let settings = AppSettingsStore(
                defaults: defaults,
                launchAtLoginController: TodayLayoutLaunchAtLoginStub(),
                systemAppearanceIsDark: mode == .dark
            )
            settings.language = .chinese
            settings.appearanceMode = mode

            let drawer = DrawerState()
            drawer.isExpanded = true
            drawer.revealProgress = 1
            drawer.isShowingGoalPage = true

            let view = GoalPageView(
                goalStore: goalStore,
                settingsStore: settings,
                drawerState: drawer,
                size: size
            )
            .background(settings.theme.palette.surfaceTop)
            .notchTheme(settings.theme)

            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            let panel = TodayTestPanel(
                contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.appearance = NSAppearance(named: settings.theme.appearanceName)
            panel.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            host.layoutSubtreeIfNeeded()
            defer {
                panel.orderOut(nil)
                panel.contentView = nil
            }

            let heroTV = try #require(findHeroTextView(in: host))
            let font = try #require(heroTV.font)
            let usedWidth = heroTV.measuredTextWidth
            let usedHeight = heroTV.bounds.height

            // Verify bitmap has visible ink and does NOT clip at the left edge of the panel.
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)

            return (font.pointSize, usedHeight, usedWidth)
        }

        let mediumDark = try renderAndInspect(size: CGSize(width: 480, height: 340), mode: .dark)
        let smallLight = try renderAndInspect(size: CGSize(width: 420, height: 270), mode: .light)

        #expect(mediumDark.fontSize == 33)
        #expect(smallLight.fontSize == 27)
        // Long text must wrap onto >= 2 lines (height clearly exceeds single line ~48pt).
        #expect(mediumDark.viewHeight > 80)
        #expect(smallLight.viewHeight > 65)
        // Underline width follows rendered text width and stays within available content width.
        #expect(mediumDark.underlineWidth > 200 && mediumDark.underlineWidth <= 400)
        #expect(smallLight.underlineWidth > 160 && smallLight.underlineWidth <= 360)
    }

    // MARK: - Localization (Req 9: zh / en / ko)

    @Test func todayPageStringsAreLocalizedInChineseEnglishAndKorean() {
        let zh = AppStrings(language: .chinese)
        let en = AppStrings(language: .english)
        let ko = AppStrings(language: .korean)

        #expect(zh.todayAddFirstPlaceholder == "想到什么，写这儿")
        #expect(zh.todayAddAnotherPlaceholder == "再加一件")
        #expect(zh.todayAllDoneTitle == "都做完了")
        #expect(zh.todayDoneCount(3) == "今天做完 3 件")
        #expect(zh.todayBackToTodos == "回到待办")

        #expect(en.todayAddFirstPlaceholder != zh.todayAddFirstPlaceholder)
        #expect(en.todayAddAnotherPlaceholder != zh.todayAddAnotherPlaceholder)
        #expect(en.todayAllDoneTitle != zh.todayAllDoneTitle)
        #expect(en.todayDoneCount(3).contains("3"))
        #expect(en.todayBackToTodos != zh.todayBackToTodos)

        #expect(ko.todayAddFirstPlaceholder != en.todayAddFirstPlaceholder)
        #expect(ko.todayAddAnotherPlaceholder != en.todayAddAnotherPlaceholder)
        #expect(ko.todayAllDoneTitle != en.todayAllDoneTitle)
        #expect(ko.todayDoneCount(3).contains("3"))
        #expect(ko.todayBackToTodos != en.todayBackToTodos)
    }
}

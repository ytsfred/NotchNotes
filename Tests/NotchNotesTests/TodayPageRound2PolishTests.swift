import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class Round2LaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct TodayPageRound2PolishTests {
    private func makeTempDir(_ prefix: String = "TodayRound2") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay(height: CGFloat = 982) -> DisplayMetrics {
        DisplayMetrics(
            displayID: 1,
            frame: NSRect(x: 0, y: 0, width: 1512, height: height),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: height - 32),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
        )
    }

    private func findTodayTextViews(in view: NSView?) -> [GoalRowNSTextView] {
        guard let view else { return [] }
        var out: [GoalRowNSTextView] = []
        if let tv = view as? GoalRowNSTextView { out.append(tv) }
        for sub in view.subviews { out.append(contentsOf: findTodayTextViews(in: sub)) }
        return out
    }

    private func topDownRect(of view: NSView, in root: NSView) -> CGRect {
        let rect = view.convert(view.bounds, to: root)
        if root.isFlipped {
            return rect
        }
        return CGRect(
            x: rect.minX,
            y: root.bounds.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func hostGoalPage(
        todos: [String],
        size: CGSize = CGSize(width: 480, height: 340),
        mode: AppearanceMode = .dark
    ) throws -> (
        window: NSWindow,
        host: NSView,
        goalStore: GoalStore,
        drawerState: DrawerState,
        cleanup: () -> Void
    ) {
        _ = NSApplication.shared
        let dir = try makeTempDir("Round2Host")
        let suite = "NotchNotesTests.Round2Host.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let goalStore = GoalStore(baseDirectoryURL: dir)
        for text in todos {
            _ = goalStore.appendTodo(text: text)
        }
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: Round2LaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let drawerState = DrawerState()
        drawerState.isExpanded = true
        drawerState.revealProgress = 1
        drawerState.isShowingGoalPage = true

        let view = GoalPageView(
            goalStore: goalStore,
            settingsStore: settings,
            drawerState: drawerState,
            size: size
        )
        .background(settings.theme.palette.surfaceTop)
        .notchTheme(settings.theme)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: settings.theme.appearanceName)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()

        return (window, host, goalStore, drawerState, {
            drawerState.cancelTodayAnimationsIfNeeded()
            window.orderOut(nil)
            window.contentView = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    // MARK: - Fix 1: Exact prototype vertical rhythm (35pt secondary pitch, 67pt hero-to-row1)

    @Test func verticalRhythmMatchesPrototypeWithinOnePointAndWrappedSecondaryDoesNotTouchNextRow() throws {
        let fixture = try hostGoalPage(
            todos: ["改完首页原型", "给长文想三个标题", "预约女儿的体检"],
            size: CGSize(width: 480, height: 340),
            mode: .dark
        )
        defer { fixture.cleanup() }

        let tvs = findTodayTextViews(in: fixture.host)
        let heroTV = try #require(tvs.first { $0.role == .hero })
        let secondaryTVs = tvs
            .filter { $0.role == .secondary }
            .sorted { topDownRect(of: $0, in: fixture.host).minY < topDownRect(of: $1, in: fixture.host).minY }
        let addTV = try #require(tvs.first { $0.role == .addRow })
        #expect(secondaryTVs.count == 2)

        let heroRect = topDownRect(of: heroTV, in: fixture.host)
        let row1Rect = topDownRect(of: secondaryTVs[0], in: fixture.host)
        let row2Rect = topDownRect(of: secondaryTVs[1], in: fixture.host)
        let addRect = topDownRect(of: addTV, in: fixture.host)

        let heroToRow1Center = row1Rect.midY - heroRect.midY
        let row1ToRow2Center = row2Rect.midY - row1Rect.midY
        let row2ToAddCenter = addRect.midY - row2Rect.midY

        #expect(abs(heroToRow1Center - 67.0) <= 1.0, "Hero center to row1 center expected 67±1pt, got \(heroToRow1Center)")
        #expect(abs(row1ToRow2Center - 35.0) <= 1.0, "Adjacent secondary center pitch expected 35±1pt, got \(row1ToRow2Center)")
        #expect(abs(row2ToAddCenter - 35.0) <= 1.0, "Last secondary to add-row center pitch expected 35±1pt, got \(row2ToAddCenter)")

        // Wrapped 2-line secondary row must still have clear visual separation (>= 9pt) from the next row.
        let wrappedFixture = try hostGoalPage(
            todos: [
                "头一件",
                "这是一条非常非常长一定会在四百八宽面板里自动折成两行显示的二级待办事项",
                "紧跟在两行后面的下一条"
            ],
            size: CGSize(width: 480, height: 340),
            mode: .dark
        )
        defer { wrappedFixture.cleanup() }

        let wrappedSecondary = findTodayTextViews(in: wrappedFixture.host)
            .filter { $0.role == .secondary }
            .sorted { topDownRect(of: $0, in: wrappedFixture.host).minY < topDownRect(of: $1, in: wrappedFixture.host).minY }
        #expect(wrappedSecondary.count == 2)
        let r1 = topDownRect(of: wrappedSecondary[0], in: wrappedFixture.host)
        let r2 = topDownRect(of: wrappedSecondary[1], in: wrappedFixture.host)
        #expect(r1.height >= 44, "Expected 2-line wrapped secondary row height >= 44pt, got \(r1.height)")
        let gapBetween = r2.minY - r1.maxY
        #expect(gapBetween >= 9.0, "Expected clear gap >= 9pt below wrapped secondary row, got \(gapBetween)")
    }

    // MARK: - Fix 2: First secondary row Y must stay within 0.5pt when hero tear animation starts

    @Test func firstSecondaryRowDoesNotJumpWhenTearStartsAcrossSingleLineThreeLineSmallAndEditedHero() throws {
        func verifyNoJump(
            label: String,
            todos: [String],
            size: CGSize,
            editHeroTo: String? = nil
        ) throws {
            let fixture = try hostGoalPage(todos: todos, size: size, mode: .dark)
            defer { fixture.cleanup() }

            if let editHeroTo, let heroID = fixture.goalStore.heroTodo?.id {
                fixture.goalStore.updateTodoText(editHeroTo, for: heroID, persistImmediately: true)
                fixture.host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                fixture.host.layoutSubtreeIfNeeded()
            }

            let row1Before = try #require(
                findTodayTextViews(in: fixture.host)
                    .filter { $0.role == .secondary }
                    .sorted { topDownRect(of: $0, in: fixture.host).minY < topDownRect(of: $1, in: fixture.host).minY }
                    .first
            )
            let yBefore = topDownRect(of: row1Before, in: fixture.host).minY

            // Trigger the real GoalPageView hero completion path (pinned mid-tear so placeholder holds hero slot).
            fixture.drawerState.todayAnimationCoordinator.pinnedElapsedForTesting = 0.48
            #expect(fixture.drawerState.triggerTodayHeroCompleteForTesting?() == true, "[\(label)] Expected hero complete trigger")
            fixture.host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            fixture.host.layoutSubtreeIfNeeded()

            let row1During = try #require(
                findTodayTextViews(in: fixture.host)
                    .filter { $0.role == .secondary }
                    .sorted { topDownRect(of: $0, in: fixture.host).minY < topDownRect(of: $1, in: fixture.host).minY }
                    .first
            )
            let yDuring = topDownRect(of: row1During, in: fixture.host).minY
            let delta = abs(yDuring - yBefore)
            #expect(delta <= 0.5, "[\(label)] First secondary row jumped by \(delta)pt (before=\(yBefore), during=\(yDuring))")
        }

        // 1. Standard 1-line hero (480px)
        try verifyNoJump(
            label: "1-line-480",
            todos: ["改完首页原型", "给长文想三个标题", "预约女儿的体检"],
            size: CGSize(width: 480, height: 340)
        )
        // 2. Long 3-line wrapping hero (480px)
        try verifyNoJump(
            label: "3-line-480",
            todos: ["收整并发布刘海笔记新版待办页，检查长标题换行和金线宽度与左缘不切字", "核对深浅主题", "量帧率"],
            size: CGSize(width: 480, height: 360)
        )
        // 3. Small panel (420px)
        try verifyNoJump(
            label: "small-420",
            todos: ["改完首页原型", "给长文想三个标题"],
            size: CGSize(width: 420, height: 270)
        )
        // 4. Edited hero expanding from 1 line to 2 lines right before tearing
        try verifyNoJump(
            label: "edited-1-to-2-lines",
            todos: ["短标题", "第二条不能跳"],
            size: CGSize(width: 480, height: 340),
            editHeroTo: "刚把短标题改长成一定会换行的两行大字待办内容"
        )
    }

    // MARK: - Fix 3: Top active dot on Today page is gold in both dark & light themes

    @Test func activeTodayDotUsesGoldInDarkAndLightWhileNotesAndInteractionStatesStayUnchanged() {
        for theme in [NotchTheme.dark, NotchTheme.light] {
            let p = theme.palette
            // Resting active Today dot -> gold!
            #expect(NoteDotsTopBar.resolvedDotFill(
                isCurrent: true,
                isGoalDot: true,
                isHovered: false,
                isActiveInteraction: false,
                palette: p
            ) == p.todayGold)

            // Resting active normal note dot -> unchanged capsuleFill!
            #expect(NoteDotsTopBar.resolvedDotFill(
                isCurrent: true,
                isGoalDot: false,
                isHovered: false,
                isActiveInteraction: false,
                palette: p
            ) == p.capsuleFill)

            // Pressed / dragging / snap-targeted current dot -> unchanged accent!
            #expect(NoteDotsTopBar.resolvedDotFill(
                isCurrent: true,
                isGoalDot: true,
                isHovered: false,
                isActiveInteraction: true,
                palette: p
            ) == p.accent)
        }
    }

    // MARK: - Fix 4: Auto-grow for long content & scrollable cap keeping add row visible

    @Test func longWrapAndTwelveTodosAutoGrowAndKeepAddRowVisible() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir("Round2AutoGrow")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.Round2AutoGrow.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let goalStore = GoalStore(baseDirectoryURL: dir)
        for i in 1...12 {
            _ = goalStore.appendTodo(text: "第 \(i) 件待办事项")
        }
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: Round2LaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese

        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [makeDisplay(height: 982)] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { true }
        )
        defer { controller.flush() }

        controller.expand(animated: false, activate: false)
        controller.drawerPanel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        controller.drawerPanel.contentView?.layoutSubtreeIfNeeded()

        // 12 todos exceed default 408pt height -> panel MUST auto-grow above 408pt!
        #expect(controller.drawerPanel.frame.height > 440, "Expected panel to auto-grow for 12 todos, got \(controller.drawerPanel.frame.height)")

        // Now verify on a height-capped viewport (480x260) that adding more todos consecutively keeps 「再加一件」 scrolled into visible bounds!
        let capped = try hostGoalPage(
            todos: (1...10).map { "第 \($0) 件待办" },
            size: CGSize(width: 480, height: 260),
            mode: .dark
        )
        defer { capped.cleanup() }
        _ = capped.goalStore.appendTodo(text: "第 11 件连续回车")
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        _ = capped.goalStore.appendTodo(text: "第 12 件连续回车")
        RunLoop.current.run(until: Date().addingTimeInterval(0.18))
        capped.host.layoutSubtreeIfNeeded()

        let addTV = try #require(findTodayTextViews(in: capped.host).first { $0.role == .addRow })
        let addRectInRoot = topDownRect(of: addTV, in: capped.host)
        #expect(addRectInRoot.minY >= 0 && addRectInRoot.maxY <= 260 - 12, "Expected 「再加一件」 scrolled fully visible inside 260pt viewport, got \(addRectInRoot)")
    }
}

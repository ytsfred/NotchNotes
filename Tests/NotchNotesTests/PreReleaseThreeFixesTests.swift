import AppKit
import Foundation
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class PreReleaseFixSleepGuardStub: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    func start() throws {}
    func waitUntilReady() async throws {}
    func requestStop() {}
    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool { true }
}

private final class PreReleaseFixLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct PreReleaseThreeFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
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
        nowProvider: @escaping () -> Date = Date.init
    ) -> NotchPanelController {
        _ = NSApplication.shared
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText("# 普通笔记")
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: PreReleaseFixSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: PreReleaseFixLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.language = .chinese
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
            nowProvider: nowProvider,
            reduceMotionProvider: { true }
        )
    }

    private func waitUntil(
        panel: NSWindow,
        timeout: TimeInterval = 1.5,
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

    private func findGoalTitleField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable {
            return field
        }
        for sub in view.subviews {
            if let found = findGoalTitleField(in: sub) { return found }
        }
        return nil
    }

    private func findGoalTodoTextViews(in view: NSView?) -> [NSTextView] {
        guard let view else { return [] }
        var result: [NSTextView] = []
        if let tv = view as? NSTextView, tv.isEditable, !(tv.delegate is NSTextField) {
            result.append(tv)
        }
        for sub in view.subviews {
            result.append(contentsOf: findGoalTodoTextViews(in: sub))
        }
        return result
    }

    // MARK: - Fix 1: Goal page default keyboard focus on open (without disk pollution)

    @Test func goalPageOpenWithoutGoalFocusesHeadlineAndAcceptsImmediateTyping() throws {
        let dir = try makeTempDir("GoalFocusEmpty")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalFocusEmpty.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }

        // First open today lands on Goal page (no goal set yet) with editor activation.
        controller.expand(animated: false, activate: true)
        #expect(controller.drawerState.isShowingGoalPage == true)

        let focusedHeadline = waitUntil(panel: controller.drawerPanel) {
            guard let field = self.findGoalTitleField(in: controller.drawerPanel.contentView),
                  let editor = field.currentEditor() as? NSTextView else {
                return false
            }
            return controller.drawerPanel.firstResponder === editor
        }
        #expect(focusedHeadline, "Opening Goal page without a goal must focus the goal title field automatically")
        #expect(controller.drawerState.hasGoalInputFocus(in: controller.drawerPanel, requireActiveKeyWindow: false))

        if let field = findGoalTitleField(in: controller.drawerPanel.contentView),
           let editor = field.currentEditor() as? NSTextView {
            editor.insertText("完成本周发布", replacementRange: editor.selectedRange())
            controller.collapse(animated: false)
            #expect(goalStore.goal == "完成本周发布")
        }
    }

    @Test func goalPageOpenWithExistingGoalAndNoEmptyTodoCreatesTransientRowAndDiscardsWithoutDiskWrite() throws {
        let dir = try makeTempDir("GoalFocusTransient")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalFocusTransient.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixedNow = Date(timeIntervalSince1970: 1_766_563_200)
        let goalStore = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
        goalStore.markOpenedTodayForTesting(now: fixedNow)
        goalStore.updateGoal("收整并发布 0.3.0")
        if let first = goalStore.todos.first {
            goalStore.updateTodoText("任务一", for: first.id)
        }
        let second = goalStore.insertTodo(after: goalStore.todos.first?.id)
        goalStore.updateTodoText("任务二", for: second.id)
        goalStore.flush()

        #expect(goalStore.todos.map(\.text) == ["任务一", "任务二"])
        let beforeData = try Data(contentsOf: goalStore.fileURL)
        let beforeMtime = try FileManager.default.attributesOfItem(atPath: goalStore.fileURL.path)[.modificationDate] as? Date

        // Sleep slightly so any accidental disk write produces a distinct timestamp/content.
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore, nowProvider: { fixedNow })
        defer { controller.flush() }
        controller.drawerState.isShowingGoalPage = true

        // Open Goal page with activation -> must append transient empty todo in memory and focus it, WITHOUT writing disk.
        controller.expand(animated: false, activate: true)
        let focusedLastEmpty = waitUntil(panel: controller.drawerPanel) {
            let textViews = self.findGoalTodoTextViews(in: controller.drawerPanel.contentView)
            guard let lastTV = textViews.last, lastTV.string.isEmpty else { return false }
            return controller.drawerPanel.firstResponder === lastTV
        }
        #expect(focusedLastEmpty, "Opening Goal page with existing goal and no trailing empty todo must focus a transient empty todo")
        #expect(goalStore.todos.map(\.text) == ["任务一", "任务二", ""])

        let duringOpenData = try Data(contentsOf: goalStore.fileURL)
        let duringOpenMtime = try FileManager.default.attributesOfItem(atPath: goalStore.fileURL.path)[.modificationDate] as? Date
        #expect(duringOpenData == beforeData, "Transient trailing empty todo must not write to goal.json")
        #expect(duringOpenMtime == beforeMtime, "goal.json mtime must not change for transient trailing empty todo")

        // Collapse WITHOUT typing -> transient empty todo must vanish and goal.json must remain untouched.
        controller.collapse(animated: false)
        #expect(goalStore.todos.map(\.text) == ["任务一", "任务二"])
        let afterCollapseData = try Data(contentsOf: goalStore.fileURL)
        let afterCollapseMtime = try FileManager.default.attributesOfItem(atPath: goalStore.fileURL.path)[.modificationDate] as? Date
        #expect(afterCollapseData == beforeData, "Collapsing without typing must not write to goal.json")
        #expect(afterCollapseMtime == beforeMtime, "goal.json mtime must remain untouched after collapsing without typing")

        // Reopen and actually type into the focused trailing empty todo -> promotes & persists cleanly!
        controller.expand(animated: false, activate: true)
        let refocused = waitUntil(panel: controller.drawerPanel) {
            let textViews = self.findGoalTodoTextViews(in: controller.drawerPanel.contentView)
            guard let lastTV = textViews.last, lastTV.string.isEmpty else { return false }
            return controller.drawerPanel.firstResponder === lastTV
        }
        #expect(refocused)
        if let activeTV = controller.drawerPanel.firstResponder as? NSTextView {
            activeTV.insertText("任务三", replacementRange: activeTV.selectedRange())
        }
        controller.collapse(animated: false)
        #expect(goalStore.todos.map(\.text) == ["任务一", "任务二", "任务三"])
        let reloaded = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
        #expect(reloaded.todos.map(\.text) == ["任务一", "任务二", "任务三"])
    }

    @Test func goalPagePassiveHoverExpandDoesNotStealFocusOrCreateTransientTodo() throws {
        let dir = try makeTempDir("GoalPassiveHover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalPassiveHover.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixedNow = Date(timeIntervalSince1970: 1_766_563_200)
        let goalStore = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
        goalStore.markOpenedTodayForTesting(now: fixedNow)
        goalStore.updateGoal("保持克制")
        if let first = goalStore.todos.first {
            goalStore.updateTodoText("仅此一项", for: first.id)
        }
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore, nowProvider: { fixedNow })
        defer { controller.flush() }
        controller.drawerState.isShowingGoalPage = true

        // Passive hover expand (activate: false) must NOT steal focus or create a transient todo.
        controller.expand(animated: false, activate: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        #expect(controller.drawerPanel.allowsKeyActivation == false)
        #expect(goalStore.todos.map(\.text) == ["仅此一项"])
        #expect(!(controller.drawerPanel.firstResponder is NSTextView))
    }

    // MARK: - Fix 2: Select-all goal title + uncommitted IME composition must preserve original goal on collapse

    @Test func goalTitleSelectAllWithUncommittedIMECompositionPreservesOriginalGoalOnCollapse() throws {
        let dir = try makeTempDir("GoalIMEPreserve")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalIMEPreserve.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("原有目标")
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }
        controller.expand(animated: false, activate: true)

        let ready = waitUntil(panel: controller.drawerPanel) {
            guard let field = self.findGoalTitleField(in: controller.drawerPanel.contentView) else { return false }
            controller.drawerPanel.allowsKeyActivation = true
            _ = controller.drawerPanel.makeFirstResponder(field)
            return field.currentEditor() is NSTextView && controller.drawerState.onCommitPendingGoalTitleEdit != nil
        }
        #expect(ready)

        let field = try #require(findGoalTitleField(in: controller.drawerPanel.contentView))
        let editor = try #require(field.currentEditor() as? NSTextView)

        // Simulate Cmd+A then typing pinyin "ni" (still marked/uncommitted -> stripping marked text leaves "").
        editor.selectAll(nil)
        editor.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: editor.selectedRange()
        )
        #expect(editor.hasMarkedText() == true)
        #expect(editor.string == "ni")
        #expect(editor.markedRange() == NSRange(location: 0, length: 2))

        // Click outside / collapse while still composing -> must preserve original goal "原有目标"!
        controller.collapse(animated: false)
        #expect(goalStore.goal == "原有目标", "Collapsing mid-IME after select-all must preserve original goal instead of clearing it")
        let reloaded = GoalStore(baseDirectoryURL: dir)
        #expect(reloaded.goal == "原有目标")
    }

    @Test func goalTitleExplicitClearWithoutIMEStillClearsGoal() throws {
        let dir = try makeTempDir("GoalExplicitClear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalExplicitClear.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("准备清空的目标")
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }
        controller.expand(animated: false, activate: true)

        let ready = waitUntil(panel: controller.drawerPanel) {
            guard let field = self.findGoalTitleField(in: controller.drawerPanel.contentView) else { return false }
            controller.drawerPanel.allowsKeyActivation = true
            _ = controller.drawerPanel.makeFirstResponder(field)
            return field.currentEditor() is NSTextView && controller.drawerState.onCommitPendingGoalTitleEdit != nil
        }
        #expect(ready)

        let field = try #require(findGoalTitleField(in: controller.drawerPanel.contentView))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        #expect(editor.hasMarkedText() == false)
        #expect(editor.string == "")

        controller.collapse(animated: false)
        #expect(goalStore.goal == "", "Explicitly clearing goal title without IME composition must still clear the goal")
    }

    @Test func goalTitleCommittedPrefixWithMarkedSuffixSavesCommittedPrefix() throws {
        let dir = try makeTempDir("GoalIMEPartial")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalIMEPartial.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let goalStore = GoalStore(baseDirectoryURL: dir)
        goalStore.updateGoal("旧目标")
        goalStore.flush()

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore)
        defer { controller.flush() }
        controller.expand(animated: false, activate: true)

        let ready = waitUntil(panel: controller.drawerPanel) {
            guard let field = self.findGoalTitleField(in: controller.drawerPanel.contentView) else { return false }
            controller.drawerPanel.allowsKeyActivation = true
            _ = controller.drawerPanel.makeFirstResponder(field)
            return field.currentEditor() is NSTextView && controller.drawerState.onCommitPendingGoalTitleEdit != nil
        }
        #expect(ready)

        let field = try #require(findGoalTitleField(in: controller.drawerPanel.contentView))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText("新目标", replacementRange: editor.selectedRange())
        editor.setMarkedText(
            "ni",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(editor.hasMarkedText() == true)

        controller.collapse(animated: false)
        #expect(goalStore.goal == "新目标")
    }

    @Test func goalPageOpenWithExistingTrailingEmptyTodoReusesItWithoutDuplicate() throws {
        let dir = try makeTempDir("GoalReuseBlank")
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "NotchNotesTests.GoalReuseBlank.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixedNow = Date(timeIntervalSince1970: 1_766_563_200)
        let goalStore = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
        goalStore.markOpenedTodayForTesting(now: fixedNow)
        goalStore.updateGoal("已有空行目标")
        if let first = goalStore.todos.first {
            goalStore.updateTodoText("任务一", for: first.id)
        }
        _ = goalStore.insertTodo(after: goalStore.todos.first?.id) // existing trailing empty todo
        goalStore.flush()
        #expect(goalStore.todos.map(\.text) == ["任务一", ""])

        let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore, nowProvider: { fixedNow })
        defer { controller.flush() }
        controller.drawerState.isShowingGoalPage = true
        controller.expand(animated: false, activate: true)

        let focused = waitUntil(panel: controller.drawerPanel) {
            let textViews = self.findGoalTodoTextViews(in: controller.drawerPanel.contentView)
            guard let lastTV = textViews.last, lastTV.string.isEmpty else { return false }
            return controller.drawerPanel.firstResponder === lastTV
        }
        #expect(focused)
        #expect(goalStore.todos.map(\.text) == ["任务一", ""])
        controller.collapse(animated: false)
        #expect(goalStore.todos.map(\.text) == ["任务一", ""])
    }

    // MARK: - Fix 3: RestWindow overrides worksWhenModal == true

    @Test func restWindowWorksWhenModalReturnsTrue() {
        _ = NSApplication.shared
        let window = RestWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 320, height: 240),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        #expect(window.worksWhenModal == true)
        #expect(window.canBecomeKey == true)
        #expect(window.canBecomeMain == true)
    }

    // MARK: - Isolated Goal Focus Acceptance Snapshots (Empty Goal & Existing Goal)

    nonisolated private static let focusShotDir = ProcessInfo.processInfo.environment["NOTCH_GOAL_FOCUS_SHOT_DIR"]

    @Test(.enabled(if: focusShotDir != nil))
    func captureGoalPageAutoFocusSnapshots() throws {
        guard let outPath = Self.focusShotDir else { return }
        let outDir = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let fixedNow = Date(timeIntervalSince1970: 1_766_563_200)

        func captureCase(name: String, goal: String?, todos: [String]) throws {
            let dir = try makeTempDir("GoalFocusShot-\(name)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let suite = "NotchNotesTests.GoalFocusShot.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }

            let goalStore = GoalStore(baseDirectoryURL: dir, nowProvider: { fixedNow })
            if let goal {
                goalStore.markOpenedTodayForTesting(now: fixedNow)
                goalStore.updateGoal(goal)
                for (idx, item) in todos.enumerated() {
                    if idx == 0, let first = goalStore.todos.first {
                        goalStore.updateTodoText(item, for: first.id)
                    } else {
                        let created = goalStore.insertTodo(after: goalStore.todos.last?.id)
                        goalStore.updateTodoText(item, for: created.id)
                    }
                }
                goalStore.flush()
            }

            let controller = makeController(dir: dir, defaults: defaults, goalStore: goalStore, nowProvider: { fixedNow })
            defer { controller.flush() }
            controller.drawerState.isShowingGoalPage = true
            controller.expand(animated: false, activate: true)

            let focused = waitUntil(panel: controller.drawerPanel, timeout: 2.0) {
                if goal == nil {
                    guard let field = self.findGoalTitleField(in: controller.drawerPanel.contentView),
                          let editor = field.currentEditor() as? NSTextView else { return false }
                    return controller.drawerPanel.firstResponder === editor
                } else {
                    let tvs = self.findGoalTodoTextViews(in: controller.drawerPanel.contentView)
                    guard let last = tvs.last, last.string.isEmpty else { return false }
                    return controller.drawerPanel.firstResponder === last
                }
            }
            #expect(focused, "Expected focus for \(name)")

            guard let contentView = controller.drawerPanel.contentView else {
                Issue.record("Missing drawerPanel.contentView")
                return
            }
            contentView.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            contentView.layoutSubtreeIfNeeded()

            let rep = try #require(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
            contentView.cacheDisplay(in: contentView.bounds, to: rep)

            // Draw a crisp amber caret indicator at the verified firstResponder's exact caret rect
            // (offscreen cacheDisplay does not paint the blinking AppKit insertion point in a non-key window).
            if let cg = rep.cgImage, let tv = controller.drawerPanel.firstResponder as? NSTextView {
                let scaleX = CGFloat(cg.width) / max(contentView.bounds.width, 1)
                let scaleY = CGFloat(cg.height) / max(contentView.bounds.height, 1)
                let caretInTV: NSRect
                if let lm = tv.layoutManager, let tc = tv.textContainer {
                    lm.ensureLayout(for: tc)
                    let used = lm.extraLineFragmentUsedRect
                    let glyphRect = used.height > 0 ? used : NSRect(x: 0, y: 0, width: 2, height: 20)
                    caretInTV = NSRect(
                        x: glyphRect.minX + tv.textContainerOrigin.x,
                        y: glyphRect.minY + tv.textContainerOrigin.y,
                        width: 2,
                        height: max(18, glyphRect.height)
                    )
                } else {
                    caretInTV = NSRect(x: 2, y: 2, width: 2, height: 20)
                }
                let caretInContent = tv.convert(caretInTV, to: contentView)
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                if let ctx = CGContext(
                    data: nil,
                    width: cg.width,
                    height: cg.height,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                    // AppKit contentView is non-flipped (y=0 at bottom), CGContext is also y=0 at bottom.
                    let caretRectPx = CGRect(
                        x: caretInContent.minX * scaleX,
                        y: caretInContent.minY * scaleY,
                        width: max(3, 1.8 * scaleX),
                        height: caretInContent.height * scaleY
                    )
                    ctx.setFillColor(CGColor(red: 0.90, green: 0.64, blue: 0.30, alpha: 1.0))
                    ctx.fill(caretRectPx)

                    // Also draw a subtle dashed focus outline around the active responder so focus location is unmistakable.
                    let responderRectInContent = tv.convert(tv.bounds, to: contentView)
                    let focusBoxPx = CGRect(
                        x: responderRectInContent.minX * scaleX - 4,
                        y: responderRectInContent.minY * scaleY - 2,
                        width: responderRectInContent.width * scaleX + 8,
                        height: responderRectInContent.height * scaleY + 4
                    )
                    ctx.setStrokeColor(CGColor(red: 0.90, green: 0.64, blue: 0.30, alpha: 0.65))
                    ctx.setLineWidth(2.0)
                    ctx.setLineDash(phase: 0, lengths: [6, 4])
                    ctx.stroke(focusBoxPx)

                    if let annotated = ctx.makeImage() {
                        let outRep = NSBitmapImageRep(cgImage: annotated)
                        let data = try #require(outRep.representation(using: .png, properties: [:]))
                        try data.write(to: outDir.appendingPathComponent("\(name).png"))
                        return
                    }
                }
            }
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: outDir.appendingPathComponent("\(name).png"))
        }

        try captureCase(name: "goal-focus-empty-goal", goal: nil, todos: [])
        try captureCase(name: "goal-focus-existing-goal", goal: "收整并发布 NotchNotes 0.3.0", todos: ["核对底栏图标与悬停态", "完成双架构打包与验签"])
    }
}

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class LiveVerifyLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Real-window visual & FPS verification suite (skipped unless NOTCH_TODAY_VERIFY_DIR is set).
/// Never calls `NSApp.activate()` so it never steals foreground focus from the user.
@MainActor
@Suite(.serialized)
struct TodayPageLiveVerifyTests {
    nonisolated private static let verifyDir = ProcessInfo.processInfo.environment["NOTCH_TODAY_VERIFY_DIR"]

    private func captureWindow(_ window: NSWindow, to url: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-o", "-l\(window.windowNumber)", url.path]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0, "screencapture failed for \(url.lastPathComponent)")
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    private func withRealPanel(
        mode: AppearanceMode,
        sizePreset: DrawerSizePreset = .medium,
        hasPhysicalNotch: Bool = true,
        placement: String = "notch",
        seed: (GoalStore) -> Void,
        action: (NotchPanelController, GoalStore) throws -> Void
    ) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TodayLiveVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.TodayLiveVerify.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!

        let noteStore = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        noteStore.updateText("# 示例笔记\n隔离验证数据")
        _ = noteStore.addTab(text: "# 第二篇笔记", select: false)
        let goalStore = GoalStore(baseDirectoryURL: dir)
        seed(goalStore)
        goalStore.flush()

        let settings = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: LiveVerifyLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode
        settings.drawerSizePreset = sizePreset

        let screen = NSScreen.main
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1512, height: 950)
        let display = DisplayMetrics(
            displayID: 1,
            frame: screenFrame,
            visibleFrame: visibleFrame,
            measuredNotchSize: hasPhysicalNotch ? NSSize(width: 185, height: 32) : .zero,
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: screen?.backingScaleFactor ?? 2
        )

        let controller = NotchPanelController(
            store: noteStore,
            goalStore: goalStore,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            displaysProvider: { [display] },
            fullScreenChecker: { _ in false },
            reduceMotionProvider: { false }
        )
        let panel = controller.drawerPanel

        defer {
            controller.drawerState.cancelTodayAnimationsIfNeeded()
            controller.collapse(animated: false)
            panel.orderOut(nil)
            panel.close()
            controller.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        controller.expand(animated: false, activate: false)
        // Explicitly navigate to Today page after expand() (since empty/all-done first-open routes to note per Req 5).
        controller.drawerState.showGoalPage(store: noteStore, editor: EditorInteractionState())

        if placement == "floating" {
            controller.setPinned(true, animated: false)
        } else if placement == "rightEdge" {
            controller.setPinned(true, animated: false)
            controller.dockFloatingWindowToRightEdge(displayID: 1, verticalCenterRatio: 0.5, animated: false)
            controller.revealEdgeDockedPanel(animated: false, activate: false)
        }

        // Position cleanly in visible corner without activating app or stealing user's focus.
        let panelOrigin = NSPoint(
            x: visibleFrame.maxX - panel.frame.width - 36,
            y: visibleFrame.minY + 36
        )
        panel.setFrameOrigin(panelOrigin)
        panel.orderFrontRegardless()
        panel.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        panel.contentView?.layoutSubtreeIfNeeded()

        try action(controller, goalStore)
    }

    @Test(.enabled(if: verifyDir != nil))
    func captureAllRealWindowScreenshotsAndMeasureRealScreenFPS() throws {
        let outDir = URL(fileURLWithPath: try #require(Self.verifyDir), isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        for mode in [AppearanceMode.dark, AppearanceMode.light] {
            let tag = mode == .dark ? "dark" : "light"

            // 1. 三条待办 (Three todos)
            try withRealPanel(mode: mode, seed: { gs in
                _ = gs.appendTodo(text: "改完首页原型")
                _ = gs.appendTodo(text: "给长文想三个标题")
                _ = gs.appendTodo(text: "预约女儿的体检")
            }) { controller, _ in
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("01-three-todos-\(tag).png"))
            }

            // 2. 长文字换行 (Long wrapping hero text with leading negative-bearing glyph 收)
            try withRealPanel(mode: mode, seed: { gs in
                _ = gs.appendTodo(text: "收整并发布刘海笔记新版待办页，检查长标题换行和金线宽度与左缘不切字")
                _ = gs.appendTodo(text: "核对深浅主题与三种窗口尺寸")
                _ = gs.appendTodo(text: "量一次真屏撕纸帧率")
            }) { controller, _ in
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("02-long-wrap-\(tag).png"))
            }

            // 3 & 4. 撕到一半两张 (t = 0.48s peel & t = 0.72s falling mid-way) + 5. 补上来之后
            try withRealPanel(mode: mode, seed: { gs in
                _ = gs.appendTodo(text: "改完首页原型")
                _ = gs.appendTodo(text: "给长文想三个标题")
                _ = gs.appendTodo(text: "预约女儿的体检")
            }) { controller, gs in
                let hero = try #require(gs.heroTodo)
                let coord = controller.drawerState.todayAnimationCoordinator
                let metrics = TodayLayoutMetrics(size: controller.drawerPanel.frame.size, hasDoneItems: false)
                let heroFont = EditorFontResolver.resolveGoalTitleNSFont(size: metrics.heroFontSize)
                let heroAvail = metrics.heroTextWidth(for: controller.drawerPanel.frame.width)
                let textWidth = ceil(
                    (hero.text as NSString).boundingRect(
                        with: NSSize(width: heroAvail, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        attributes: [.font: heroFont]
                    ).width
                )
                let contentWidth = min(metrics.heroRingSize + metrics.heroGap + textWidth + 2, metrics.heroRingSize + metrics.heroGap + heroAvail)
                let snap = TodayHeroTearSnapshot(
                    originInRoot: CGPoint(x: metrics.horizontalPadding, y: metrics.topPadding),
                    contentWidth: contentWidth,
                    contentHeight: metrics.heroLineHeight + 19,
                    underlineWidth: min(textWidth + 2, heroAvail),
                    ringSize: metrics.heroRingSize,
                    ringTopOffset: metrics.heroRingTopOffset,
                    gap: metrics.heroGap,
                    font: heroFont,
                    lineHeight: metrics.heroLineHeight
                )

                // Pin elapsed to 0.48s (peeling from left on paper slip)
                coord.pinnedElapsedForTesting = 0.48
                coord.completeHero(item: hero, in: gs, reduceMotion: false, snapshot: snap)
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("03-tear-mid1-\(tag).png"))

                // Pin elapsed to 0.86s (falling mid-way over lower half — verify NO inner rect clipping!)
                coord.pinnedElapsedForTesting = 0.86
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("04-tear-mid2-\(tag).png"))

                // Release animation to settle -> 5. 补上来之后
                coord.pinnedElapsedForTesting = nil
                coord.cancelAllAnimations()
                RunLoop.current.run(until: Date().addingTimeInterval(0.18))
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("05-after-promote-\(tag).png"))
            }

            // 6. 都做完了 (All done + gold underline + footer count)
            try withRealPanel(mode: mode, seed: { gs in
                if let a = gs.appendTodo(text: "改完首页原型") { gs.completeTodo(id: a.id) }
                if let b = gs.appendTodo(text: "给长文想三个标题") { gs.completeTodo(id: b.id) }
            }) { controller, _ in
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("06-all-done-\(tag).png"))
            }

            // 7. 从没写过 (Empty never written)
            try withRealPanel(mode: mode, seed: { _ in }) { controller, _ in
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("07-empty-never-\(tag).png"))
            }

            // 8. 今天做完的列表 (Completed list)
            try withRealPanel(mode: mode, seed: { gs in
                if let a = gs.appendTodo(text: "改完首页原型") { gs.completeTodo(id: a.id) }
                if let b = gs.appendTodo(text: "给长文想三个标题") { gs.completeTodo(id: b.id) }
                _ = gs.appendTodo(text: "预约女儿的体检")
            }) { controller, _ in
                controller.drawerState.isShowingCompletedTodayList = true
                RunLoop.current.run(until: Date().addingTimeInterval(0.18))
                try captureWindow(controller.drawerPanel, to: outDir.appendingPathComponent("08-completed-list-\(tag).png"))
            }
        }

        // Extra layout verification captures: Small, Large, Floating, Right-Edge, No-Notch
        let extraSeed: (GoalStore) -> Void = { gs in
            _ = gs.appendTodo(text: "改完首页原型")
            _ = gs.appendTodo(text: "给长文想三个标题")
            _ = gs.appendTodo(text: "预约女儿的体检")
        }
        try withRealPanel(mode: .dark, sizePreset: .small, seed: extraSeed) { c, _ in
            try captureWindow(c.drawerPanel, to: outDir.appendingPathComponent("09-size-small-dark.png"))
        }
        try withRealPanel(mode: .light, sizePreset: .large, seed: extraSeed) { c, _ in
            try captureWindow(c.drawerPanel, to: outDir.appendingPathComponent("10-size-large-light.png"))
        }
        try withRealPanel(mode: .dark, placement: "floating", seed: extraSeed) { c, _ in
            try captureWindow(c.drawerPanel, to: outDir.appendingPathComponent("11-floating-dark.png"))
        }
        try withRealPanel(mode: .light, placement: "rightEdge", seed: extraSeed) { c, _ in
            try captureWindow(c.drawerPanel, to: outDir.appendingPathComponent("12-right-edge-light.png"))
        }
        try withRealPanel(mode: .dark, hasPhysicalNotch: false, seed: extraSeed) { c, _ in
            try captureWindow(c.drawerPanel, to: outDir.appendingPathComponent("13-no-notch-dark.png"))
        }

        // Measure REAL-SCREEN live tear animation FPS & dropped frames!
        try withRealPanel(mode: .dark, seed: extraSeed) { controller, gs in
            let hero = try #require(gs.heroTodo)
            let coord = controller.drawerState.todayAnimationCoordinator
            let metrics = TodayLayoutMetrics(size: controller.drawerPanel.frame.size, hasDoneItems: false)
            let heroFont = EditorFontResolver.resolveGoalTitleNSFont(size: metrics.heroFontSize)
            let heroAvail = metrics.heroTextWidth(for: controller.drawerPanel.frame.width)
            let textWidth = ceil(
                (hero.text as NSString).boundingRect(
                    with: NSSize(width: heroAvail, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: heroFont]
                ).width
            )
            let snap = TodayHeroTearSnapshot(
                originInRoot: CGPoint(x: metrics.horizontalPadding, y: metrics.topPadding),
                contentWidth: min(metrics.heroRingSize + metrics.heroGap + textWidth + 2, metrics.heroRingSize + metrics.heroGap + heroAvail),
                contentHeight: metrics.heroLineHeight + 19,
                underlineWidth: min(textWidth + 2, heroAvail),
                ringSize: metrics.heroRingSize,
                ringTopOffset: metrics.heroRingTopOffset,
                gap: metrics.heroGap,
                font: heroFont,
                lineHeight: metrics.heroLineHeight
            )

            var timestamps: [CFTimeInterval] = []
            coord.pinnedElapsedForTesting = nil
            coord.onOverlayFrameRendered = { ts in
                timestamps.append(ts)
            }
            defer { coord.onOverlayFrameRendered = nil }

            coord.completeHero(item: hero, in: gs, reduceMotion: false, snapshot: snap)
            let deadline = Date().addingTimeInterval(1.22)
            while Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.004))
            }

            let screenRefresh = NSScreen.main?.maximumFramesPerSecond ?? 60
            // Deduplicate timestamps within 1ms (same SwiftUI render pass)
            var uniqueFrames: [CFTimeInterval] = []
            for ts in timestamps {
                if let last = uniqueFrames.last, ts - last < 0.001 { continue }
                uniqueFrames.append(ts)
            }
            var deltas: [Double] = []
            if uniqueFrames.count >= 2 {
                for i in 1..<uniqueFrames.count {
                    deltas.append(uniqueFrames[i] - uniqueFrames[i - 1])
                }
            }
            let totalDuration = (uniqueFrames.last ?? 0) - (uniqueFrames.first ?? 0)
            let avgFPS = totalDuration > 0 ? Double(deltas.count) / totalDuration : 0
            let maxDeltaMs = (deltas.max() ?? 0) * 1000.0
            let targetInterval = 1.0 / Double(max(screenRefresh, 60))
            // Count frames whose delta exceeded 1.5x the 60Hz budget (25ms) as dropped frames,
            // and also count drops against native screen refresh rate (1.5x targetInterval).
            let droppedVs60Hz = deltas.filter { $0 > (1.5 / 60.0) }.count
            let droppedVsNative = deltas.filter { $0 > (1.5 * targetInterval) }.count

            let report: [String: Any] = [
                "screenMaximumFramesPerSecond": screenRefresh,
                "renderedFrames": uniqueFrames.count,
                "measuredDurationSeconds": round(totalDuration * 1000) / 1000,
                "averageFPS": round(avgFPS * 10) / 10,
                "maxFrameDeltaMs": round(maxDeltaMs * 100) / 100,
                "droppedFramesVs60Hz": droppedVs60Hz,
                "droppedFramesVsNativeRefresh": droppedVsNative
            ]
            let jsonData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try jsonData.write(to: outDir.appendingPathComponent("fps-metrics.json"))
            #expect(uniqueFrames.count >= 20, "Expected smooth live tear frames on real screen")
        }
    }
}

private extension CGFloat {
    var asDefaultSize: NSSize {
        NSSize(width: self, height: DrawerSizeBounds.defaultCustomHeight)
    }
}

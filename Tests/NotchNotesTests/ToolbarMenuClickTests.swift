import AppKit
import SwiftUI
import XCTest
@testable import NotchNotes

/// 底栏右侧的菜单按钮必须整块可点：看得见、会高亮的地方，点下去就要弹出菜单。
/// 必须用 XCTest：真实弹出菜单会让 swift-testing 的主循环提前结束，进程以 0 退出、后面的测试不跑却显示通过。
@MainActor
final class ToolbarMenuClickTests: XCTestCase {
    /// 记录菜单是否弹出，并立刻关掉，避免测试卡在菜单跟踪循环里。
    @MainActor
    private final class MenuProbe: NSObject {
        private(set) var openedItemCounts: [Int] = []

        override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(menuDidBegin(_:)),
                name: NSMenu.didBeginTrackingNotification,
                object: nil
            )
        }

        func stop() { NotificationCenter.default.removeObserver(self) }

        @objc private func menuDidBegin(_ notification: Notification) {
            guard let menu = notification.object as? NSMenu else { return }
            openedItemCounts.append(menu.items.count)
            // 通知发出时跟踪循环还没真正开始，当场取消可能无效，所以隔一小会儿反复取消。
            for delay in stride(from: 0.02, through: 0.5, by: 0.04) {
                let timer = Timer(timeInterval: delay, repeats: false) { _ in
                    MainActor.assumeIsolated { menu.cancelTrackingWithoutAnimation() }
                }
                RunLoop.current.add(timer, forMode: .eventTracking)
                RunLoop.current.add(timer, forMode: .common)
            }
        }
    }

    /// 在底栏坐标 `point` 处真实按下并松开一次鼠标，返回弹出的菜单数与计时器状态。
    private struct ToolbarClickResult {
        let openedMenus: [Int]
        let timerActive: Bool
        let timerClock: String
        let timerSeconds: Int
    }

    private func clickToolbar(
        at points: [NSPoint],
        width: CGFloat,
        rightClick: Bool = false,
        legacyStoredFocusMinutes: Any? = nil
    ) throws -> ToolbarClickResult {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToolbarMenuClick-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.ToolbarMenuClick.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        if let legacyStoredFocusMinutes {
            defaults.set(legacyStoredFocusMinutes, forKey: "notchNotes.focusMinutes")
        }

        let fixedNow = Date(timeIntervalSince1970: 10_000)
        let focusTimer = FocusTimer(now: { fixedNow }, chime: {})
        defer { focusTimer.stop() }
        let size = NSSize(width: width, height: NotebookContentLayoutMetrics.markdownToolbarHeight)
        let settings = AppSettingsStore(defaults: defaults)
        let toolbar = MarkdownShortcutToolbar(
            store: NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json")),
            settingsStore: settings,
            workspaceState: NotebookWorkspaceState(),
            drawerState: DrawerState(focusTimer: focusTimer),
            editorInteractionState: EditorInteractionState(),
            drawerSize: size
        )
        .frame(width: size.width, height: size.height)
        .notchTheme(settings.theme)

        let host = FirstMouseHostingView(rootView: toolbar)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.orderOut(nil)
        }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        let windowNumber = window.windowNumber
        let downType: NSEvent.EventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: NSEvent.EventType = rightClick ? .rightMouseUp : .leftMouseUp

        let openedMenus = try points.map { point in
            let probe = MenuProbe()
            defer { probe.stop() }
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: (type == .leftMouseDown || type == .rightMouseDown) ? 1 : 0
                ))
            }
            window.sendEvent(try event(downType))
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            window.sendEvent(try event(upType))
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            return probe.openedItemCounts.count
        }
        return ToolbarClickResult(
            openedMenus: openedMenus,
            timerActive: focusTimer.active,
            timerClock: focusTimer.clock,
            timerSeconds: focusTimer.seconds
        )
    }

    func testSettingsGearOpensMenuAcrossItsWholeButton() throws {
        for width: CGFloat in [380, 480, 640] {
            try assertSettingsGearOpensMenu(width: width)
        }
    }

    private func assertSettingsGearOpensMenu(width: CGFloat) throws {
        let midY = NotebookContentLayoutMetrics.markdownToolbarHeight / 2
        let buttonWidth = RightToolbarIconMetrics.buttonWidth(compact: width <= 395)
        let midX = width - 12 - buttonWidth / 2
        let dx = buttonWidth / 2 - 2
        let dy = RightToolbarIconMetrics.buttonSize / 2 - 2
        let points = [(0, 0), (-dx, 0), (dx, 0), (0, dy), (0, -dy), (-dx, dy), (dx, -dy)]
            .map { NSPoint(x: midX + $0.0, y: midY + $0.1) }

        let result = try clickToolbar(at: points, width: width)
        XCTAssertEqual(result.openedMenus, points.map { _ in 1 }, "底栏宽 \(width)")
    }
}

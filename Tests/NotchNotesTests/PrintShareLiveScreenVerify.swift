import AppKit
import CoreGraphics
import Foundation
import SleepGuardCore
import Testing
@testable import NotchNotes

@MainActor
private final class LiveVerifySleepGuardStub: SystemSleepGuardControlling {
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

private final class LiveVerifyLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Minimal live-screen verification harness (NEVER compiled into the app binary or release bundle).
/// Only runs when NOTCH_LIVE_SCREEN_VERIFY_DIR is explicitly set.
/// Instantiates ONLY PrintPreviewController + PinnedPaperManager with an isolated temporary directory,
/// captures ONLY our own windows by CGWindowID (never captures the full screen), and closes immediately.
@Suite(.serialized)
@MainActor
struct PrintShareLiveScreenVerify {
    nonisolated private static let outputDir = ProcessInfo.processInfo.environment["NOTCH_LIVE_SCREEN_VERIFY_DIR"]

    private static let sampleMarkdown = """
    # 周末露营清单
    - [x] 帐篷和地钉
    - [x] 炉头、气罐
    - [ ] 冰袋提前一晚冻上
    - [ ] 驱蚊液、头灯

    周六 9 点出发，东西先放后备箱左边，到了先搭帐篷再生火。
    """

    private nonisolated static func captureWindowAsync(windowNumber: Int, to url: URL) async -> Bool {
        guard windowNumber > 0 else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-x", "-o", "-l", "\(windowNumber)", url.path]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let ok = proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path)
                    continuation.resume(returning: ok)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    @Test(.enabled(if: outputDir != nil))
    func runLiveScreenVerificationAndShadowHitCheck() async throws {
        guard let outputDir = Self.outputDir else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LivePrintVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveVerify.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: LiveVerifySleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt

        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)
        let display = try #require(NSScreen.main?.displayMetrics ?? NSScreen.screens.first?.displayMetrics)

        let preview = PrintPreviewController(
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true,
            reduceMotionProvider: { false }
        )
        defer { preview.dismiss(animated: false) }

        var reportLines: [String] = []
        reportLines.append("Display: id=\(display.displayID) frame=\(display.frame) hasPhysicalNotch=\(display.measuredNotchSize.width > 0)")

        // 1. Present PrintPreviewController on real screen and capture continuous frames asynchronously
        // so DispatchQueue.main and CADisplayLink run freely without main-thread stalls.
        let startWall = ProcessInfo.processInfo.systemUptime
        preview.present(markdown: Self.sampleMarkdown, on: display, initialDelay: 0.02)

        try await Task.sleep(for: .milliseconds(60))
        let previewWinID = try #require(preview.previewWindowNumberForTesting)
        reportLines.append("Preview windowNumber=\(previewWinID)")

        var frameCount = 0
        var lastTickTime = ProcessInfo.processInfo.systemUptime
        var maxSampleInterval: TimeInterval = 0
        var feedYValues: [CGFloat] = []
        var monotonicViolations = 0
        var settledWallTime: TimeInterval?

        let deadline = startWall + 5.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = now - lastTickTime
            if frameCount > 0 {
                maxSampleInterval = max(maxSampleInterval, dt)
            }
            lastTickTime = now

            let phase = preview.motion?.phase ?? .idle
            let transY = preview.motion?.paperTranslationY ?? 0
            let slotH = preview.slotPillFrameForTesting?.height ?? 0
            if phase == .feeding || phase == .pauseBeforeTear {
                if let prev = feedYValues.last, transY < prev - 0.5 {
                    monotonicViolations += 1
                }
                feedYValues.append(transY)
            }

            if frameCount < 22 {
                let filename = String(format: "frame-%02d-%@.png", frameCount + 1, "\(phase)")
                let captured = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent(filename))
                reportLines.append(String(format: "  frame %02d t=%.3fs dt=%.3fs phase=%@ y=%.1f slotH=%.1f captured=%@",
                                          frameCount + 1, now - startWall, dt, "\(phase)", transY, slotH, "\(captured)"))
                frameCount += 1
            }

            if phase == .settled && preview.isActionBarVisibleForTesting {
                settledWallTime = now - startWall
                try await Task.sleep(for: .milliseconds(320))
                _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-01-settled-receipt.png"))
                break
            }

            try await Task.sleep(for: .milliseconds(160))
        }

        let totalElapsed = settledWallTime ?? (ProcessInfo.processInfo.systemUptime - startWall)
        reportLines.append(String(format: "Total settled duration: %.3fs, frames captured: %d, max sample interval: %.3fs, feed monotonic violations: %d",
                                  totalElapsed, frameCount, maxSampleInterval, monotonicViolations))

        // 2. Switch paper styles on live window
        preview.switchStyle(to: .warm)
        try await Task.sleep(for: .milliseconds(160))
        _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-02-switched-warm.png"))

        preview.switchStyle(to: .ink)
        try await Task.sleep(for: .milliseconds(160))
        _ = await Self.captureWindowAsync(windowNumber: previewWinID, to: outURL.appendingPathComponent("live-03-switched-ink.png"))

        preview.dismiss(animated: false)
        try await Task.sleep(for: .milliseconds(80))

        // 3. Pin a paper on real screen, capture normal & hover-close states, AND verify Item #11 click-through
        let pinnedStore = PinnedPaperStore(baseDirectoryURL: tempDir)
        let manager = PinnedPaperManager(
            store: pinnedStore,
            settingsStore: settings,
            imageStore: imageStore,
            allowsWindowPresentation: true
        )
        let pinned = manager.pin(
            snapshot: PaperSnapshot(markdown: Self.sampleMarkdown, style: .receipt),
            on: display,
            suggestedScreenOrigin: CGPoint(x: display.visibleFrame.midX - 120, y: display.visibleFrame.midY - 120),
            allDisplays: [display]
        )
        defer { manager.dismiss(id: pinned.id, animated: false) }

        try await Task.sleep(for: .milliseconds(160))
        let pinnedPanel = try #require(manager.panelForTesting(id: pinned.id))
        let pinnedWinID = pinnedPanel.windowNumber
        _ = await Self.captureWindowAsync(windowNumber: pinnedWinID, to: outURL.appendingPathComponent("live-04-pinned-normal.png"))

        manager.setHoverCloseVisibleForTesting(id: pinned.id, visible: true)
        try await Task.sleep(for: .milliseconds(220))
        _ = await Self.captureWindowAsync(windowNumber: pinnedWinID, to: outURL.appendingPathComponent("live-05-pinned-hover-close.png"))

        // Item #11 live WindowServer hit-test across multiple shadow-margin points
        let backingWindow = NSWindow(
            contentRect: pinnedPanel.frame.insetBy(dx: -40, dy: -40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        backingWindow.isOpaque = true
        backingWindow.backgroundColor = NSColor(hex: 0x336699)
        backingWindow.level = .floating - 1
        backingWindow.isReleasedWhenClosed = false
        backingWindow.orderFrontRegardless()
        pinnedPanel.orderFrontRegardless()
        defer {
            backingWindow.orderOut(nil)
            backingWindow.close()
        }
        try await Task.sleep(for: .milliseconds(120))

        let pFrame = pinnedPanel.frame
        let centerPt = NSPoint(x: pFrame.midX, y: pFrame.minY + pFrame.height * 0.5)
        // Paper bottom edge is at pFrame.minY + 30 (shadowPadBottom = 30). Test 2pt, 8pt, and 20pt below paper bottom edge!
        let shadow2pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 28)
        let shadow8pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 22)
        let shadow20pt = NSPoint(x: pFrame.midX, y: pFrame.minY + 10)
        let farCorner = NSPoint(x: pFrame.minX + 2, y: pFrame.minY + 2)

        let backingWinID = backingWindow.windowNumber
        let hits: [(String, NSPoint)] = [
            ("centerPt (inside paper)", centerPt),
            ("shadow2pt (2pt below paper bottom)", shadow2pt),
            ("shadow8pt (8pt below paper bottom)", shadow8pt),
            ("shadow20pt (20pt below paper bottom)", shadow20pt),
            ("farCorner (2pt inside window corner)", farCorner)
        ]
        reportLines.append("Item #11 WindowServer hit-test (pinnedWinID=\(pinnedWinID), backingWinID=\(backingWinID)):")
        for (label, pt) in hits {
            let hit = NSWindow.windowNumber(at: pt, belowWindowWithWindowNumber: 0)
            reportLines.append("  \(label) -> hitWindow=\(hit) (blocks=\(hit == pinnedWinID), passesToBacking=\(hit == backingWinID))")
        }

        let reportText = reportLines.joined(separator: "\n") + "\n"
        try reportText.write(to: outURL.appendingPathComponent("live-verify-report.txt"), atomically: true, encoding: .utf8)

        #expect(frameCount >= 12)
        #expect(monotonicViolations == 0)
        #expect(settledWallTime != nil)
    }

    /// Runs the full print animation WITHOUT calling screencapture so CADisplayLink runs
    /// at full native refresh rate. Measures BOTH the built-in notched display (if online)
    /// and any external display, recording exact refresh rate, frame count, max interval,
    /// and dropped frames (>1.5x frame duration).
    @Test(.enabled(if: outputDir != nil))
    func measureLiveDisplayLinkSmoothness() async throws {
        guard let outputDir = Self.outputDir else { return }
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveFPSVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.LiveFPS.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: LiveVerifySleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: LiveVerifyLaunchAtLoginStub()
        )
        settings.language = .chinese
        settings.printPaperStyle = .receipt
        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)

        let displays = NSScreen.screens.compactMap(\.displayMetrics)
        // Test built-in notched display first (if online) and one non-notched display (if online)
        var targets: [DisplayMetrics] = []
        if let notchedBuiltIn = displays.first(where: { $0.isBuiltIn && $0.measuredNotchSize.width > 0 }) {
            targets.append(notchedBuiltIn)
        }
        if let external = displays.first(where: { !$0.isBuiltIn }) {
            targets.append(external)
        }
        if targets.isEmpty, let first = displays.first {
            targets.append(first)
        }

        var lines: [String] = []
        for display in targets {
            let preview = PrintPreviewController(
                settingsStore: settings,
                imageStore: imageStore,
                allowsWindowPresentation: true,
                reduceMotionProvider: { false }
            )
            defer { preview.dismiss(animated: false) }

            preview.present(markdown: Self.sampleMarkdown, on: display, initialDelay: 0.02)
            let deadline = ProcessInfo.processInfo.systemUptime + 5.0
            while ProcessInfo.processInfo.systemUptime < deadline {
                if preview.motion?.phase == .settled && preview.isActionBarVisibleForTesting {
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }

            let telemetry = try #require(preview.frameTelemetryForTesting())
            let label = display.isBuiltIn ? "Built-in(notched=\(telemetry.hasPhysicalNotch))" : "External(notched=\(telemetry.hasPhysicalNotch))"
            let summary = String(
                format: "[LiveFPS] %@ id=%u refresh=%.0fHz expectedDt=%.2fms frames=%d total=%.3fs maxInterval=%.2fms droppedOver1.5x=%d",
                label,
                telemetry.displayID,
                telemetry.refreshRateHz,
                telemetry.expectedFrameDuration * 1000,
                telemetry.frameCount,
                telemetry.totalDuration,
                telemetry.maxFrameInterval * 1000,
                telemetry.droppedOver1_5xCount
            )
            print(summary)
            lines.append(summary)
            preview.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(80))
        }

        try (lines.joined(separator: "\n") + "\n")
            .write(to: outURL.appendingPathComponent("live-fps-telemetry.txt"), atomically: true, encoding: .utf8)
    }
}

import AppKit
import Foundation
import Testing
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct PreReleaseFollowUpFixesTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDisplay(
        id: CGDirectDisplayID = 1,
        frame: NSRect = NSRect(x: 0, y: 0, width: 1512, height: 982)
    ) -> DisplayMetrics {
        DisplayMetrics(
            displayID: id,
            frame: frame,
            visibleFrame: NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height - 32),
            measuredNotchSize: NSSize(width: 185, height: 32),
            isBuiltIn: true,
            isMain: true,
            backingScaleFactor: 2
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

    // MARK: - Fix 2: Rest overlay adapts to screen plug/unplug without resetting countdown, skip hold, or finished state

    @MainActor
    private final class ScreenBox {
        var screens: [RestScreenDescriptor]
        init(_ screens: [RestScreenDescriptor]) { self.screens = screens }
    }

    @Test func restOverlayRebuildsForPluggedAndUnpluggedDisplaysWhilePreservingCountdownAndSkipHoldProgress() async throws {
        _ = NSApplication.shared
        var now = Date(timeIntervalSince1970: 10_000)
        let timer = FocusTimer(now: { now }, chime: {})
        defer { timer.stop() }

        let builtInFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let externalFrame = NSRect(x: 1512, y: 0, width: 2560, height: 1440)
        let screenBox = ScreenBox([
            RestScreenDescriptor(displayID: 1, frame: builtInFrame)
        ])

        let overlay = FocusOverlayController(
            timer: timer,
            strings: { AppStrings(language: .chinese) },
            allowsWindowPresentation: true,
            screensProvider: { screenBox.screens },
            pointerLocationProvider: { NSPoint(x: 200, y: 200) },
            activatesAppOnPresentation: false,
            presentsWindowsOnScreen: false
        )

        timer.start()
        now += 25 * 60
        timer.refresh()
        try await Task.sleep(for: .milliseconds(50))

        #expect(timer.resting == true)
        #expect(overlay.isShowingRest == true)
        #expect(overlay.restWindowsByDisplayID.count == 1)
        #expect(overlay.restWindowsByDisplayID[1]?.frame == builtInFrame)

        // Advance 60 seconds into rest and simulate an in-progress hold-to-skip gesture.
        now += 60
        timer.refresh()
        let remainingBeforePlug = timer.seconds
        #expect(remainingBeforePlug == 240)
        overlay.skipHoldState.isPressing = true
        overlay.skipHoldState.progress = 0.65
        let originalBuiltInWindow = try #require(overlay.restWindowsByDisplayID[1])

        // Plug in a new external display -> new screen must be covered immediately without resetting state.
        screenBox.screens = [
            RestScreenDescriptor(displayID: 1, frame: builtInFrame),
            RestScreenDescriptor(displayID: 2, frame: externalFrame)
        ]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        #expect(overlay.restWindowsByDisplayID.count == 2)
        #expect(overlay.restWindowsByDisplayID[1] === originalBuiltInWindow)
        #expect(overlay.restWindowsByDisplayID[2]?.frame == externalFrame)
        #expect(timer.seconds == remainingBeforePlug)
        #expect(timer.resting == true)
        #expect(timer.finished == false)
        #expect(overlay.skipHoldState.isPressing == true)
        #expect(overlay.skipHoldState.progress == 0.65)

        // Unplug the big external display and shift/resize the built-in display -> overlay must refit cleanly.
        let resizedBuiltInFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        screenBox.screens = [
            RestScreenDescriptor(displayID: 1, frame: resizedBuiltInFrame)
        ]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        #expect(overlay.restWindowsByDisplayID.count == 1)
        #expect(overlay.restWindowsByDisplayID[2] == nil)
        #expect(overlay.restWindowsByDisplayID[1] === originalBuiltInWindow)
        #expect(overlay.restWindowsByDisplayID[1]?.frame == resizedBuiltInFrame)
        #expect(timer.seconds == remainingBeforePlug)
        #expect(overlay.skipHoldState.isPressing == true)
        #expect(overlay.skipHoldState.progress == 0.65)
    }

    @Test func restOverlayPreservesFinishedButtonStateAcrossDisplayUnplug() async throws {
        _ = NSApplication.shared
        var now = Date(timeIntervalSince1970: 20_000)
        let timer = FocusTimer(now: { now }, chime: {})
        defer { timer.stop() }

        let bigExternalFrame = NSRect(x: 0, y: 0, width: 3840, height: 2160)
        let builtInSecondaryFrame = NSRect(x: 3840, y: 0, width: 1512, height: 982)
        let screenBox = ScreenBox([
            RestScreenDescriptor(displayID: 10, frame: bigExternalFrame),
            RestScreenDescriptor(displayID: 1, frame: builtInSecondaryFrame)
        ])

        let overlay = FocusOverlayController(
            timer: timer,
            strings: { AppStrings(language: .chinese) },
            allowsWindowPresentation: true,
            screensProvider: { screenBox.screens },
            pointerLocationProvider: { NSPoint(x: 100, y: 100) },
            activatesAppOnPresentation: false,
            presentsWindowsOnScreen: false
        )

        timer.start()
        now += 25 * 60
        timer.refresh()
        now += 5 * 60
        timer.refresh()
        try await Task.sleep(for: .milliseconds(50))

        #expect(timer.finished == true)
        #expect(timer.rounds == 1)
        #expect(overlay.isShowingRest == true)
        #expect(overlay.restWindowsByDisplayID.count == 2)

        // Unplug the big external display so built-in becomes origin (0, 0).
        let soloBuiltInFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        screenBox.screens = [RestScreenDescriptor(displayID: 1, frame: soloBuiltInFrame)]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        #expect(overlay.isShowingRest == true)
        #expect(timer.finished == true)
        #expect(timer.rounds == 1)
        #expect(overlay.restWindowsByDisplayID.count == 1)
        #expect(overlay.restWindowsByDisplayID[1]?.frame == soloBuiltInFrame)
    }

    // Note: Fix 3 live Unix-socket CLI tests live in `CLIIPCTests` (XCTest, serial `@MainActor`)
    // so parallel Swift Testing `@MainActor` suites cannot starve `IPCClient`'s 5s read timeout
    // or the IPC server's 10s reply semaphore.
}

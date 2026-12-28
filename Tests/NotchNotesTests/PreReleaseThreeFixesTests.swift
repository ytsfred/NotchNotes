import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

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
}

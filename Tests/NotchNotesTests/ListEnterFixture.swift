import AppKit
import MarkdownEngine
import SleepGuardCore
import SwiftUI
import XCTest
@testable import NotchNotes

@MainActor
private final class ListEnterSleepGuardStub: SystemSleepGuardControlling {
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

private final class ListEnterLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// The real notebook view in an off-screen window, with temporary notes and
/// settings, so key presses travel the same path they do in the app.
@MainActor
struct ListEnterFixture {
    let drawer: DrawerState
    let store: NoteStore
    let settings: AppSettingsStore
    let editorState: EditorInteractionState
    let slashSession: SlashCommandSession
    let window: NSWindow
    let cleanup: @MainActor () -> Void

    func textView() -> NSTextView? {
        window.contentView?.listEnterFirstSubview(ofType: NSTextView.self)
    }

    func spin(_ seconds: TimeInterval = 0.2) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Sends a Return key event through the window, as a keyboard would.
    func pressReturn(_ textView: NSTextView) {
        pressKey(textView, characters: "\r", keyCode: 36)
    }

    func pressKey(_ textView: NSTextView, characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        window.makeFirstResponder(textView)
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
        textView.keyDown(with: event)
        spin(0.05)
    }

    /// Places the caret, then types Return, then lets SwiftUI and the store settle.
    func returnKey(at location: Int, in textView: NSTextView) {
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: location, length: 0))
        spin(0.05)
        pressReturn(textView)
        spin()
    }

    static func make(
        text: String,
        theme: AppearanceMode = .dark,
        fontStyle: EditorFontStyle = .system,
        size: NSSize? = nil,
        usePanel: Bool = false
    ) throws -> ListEnterFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ListEnter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suiteName = "ListEnter.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ListEnterSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ListEnterLaunchAtLoginStub(),
            systemAppearanceIsDark: true
        )
        settings.appearanceMode = theme
        settings.editorFontStyle = fontStyle
        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1
        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32)
        )
        let editorState = EditorInteractionState()
        let slashSession = SlashCommandSession()
        let frameSize = size ?? layout.expandedSize
        let view = NotebookView(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: editorState,
            slashSession: slashSession,
            layout: layout
        )
        .frame(width: frameSize.width, height: frameSize.height)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: frameSize)
        let window: NSWindow
        if usePanel {
            let panel = NotchPanel()
            panel.allowsKeyActivation = true
            panel.setFrame(host.frame, display: false)
            window = panel
        } else {
            window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        return ListEnterFixture(
            drawer: drawer,
            store: store,
            settings: settings,
            editorState: editorState,
            slashSession: slashSession,
            window: window
        ) {
            window.contentView = nil
            store.flush(waitForDisk: true)
            try? FileManager.default.removeItem(at: dir)
            UserDefaults.removeTestSuiteAndPlist(named: suiteName)
        }
    }
}

extension NSView {
    func listEnterFirstSubview<T: NSView>(ofType type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let match = subview.listEnterFirstSubview(ofType: type) { return match }
        }
        return nil
    }
}

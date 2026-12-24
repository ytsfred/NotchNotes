import AppKit
import Combine
import MarkdownEngine
import SleepGuardCore
import SwiftUI
import XCTest
@testable import NotchNotes

@MainActor
private final class ThemeSleepGuardStub: SystemSleepGuardControlling {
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

private final class ThemeLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
final class AppearanceThemeTests: XCTestCase {

    // MARK: - Setting: three choices, default, persistence

    func testAppearanceDefaultsToFollowSystem() {
        let store = makeSettings(defaults: makeDefaults())
        XCTAssertEqual(store.appearanceMode, .system)
        XCTAssertEqual(AppearanceMode.allCases, [.system, .light, .dark])
    }

    func testEachAppearanceChoiceIsSavedAndRestored() {
        let defaults = makeDefaults()
        for mode in [AppearanceMode.light, .dark, .system] {
            let store = makeSettings(defaults: defaults)
            store.appearanceMode = mode
            let restored = makeSettings(defaults: defaults)
            XCTAssertEqual(restored.appearanceMode, mode, "\(mode) should survive a restart")
        }
    }

    func testUnknownStoredAppearanceFallsBackToFollowSystem() {
        let defaults = makeDefaults()
        defaults.set("sepia", forKey: "notchNotes.appearanceMode")
        XCTAssertEqual(makeSettings(defaults: defaults).appearanceMode, .system)
    }

    // MARK: - Resolving the theme

    func testFollowSystemTracksSystemAppearanceLive() {
        let store = makeSettings(defaults: makeDefaults(), systemIsDark: false)
        XCTAssertEqual(store.theme, .light)

        var published: [NotchTheme] = []
        let cancellable = store.$theme.dropFirst().sink { published.append($0) }
        store.systemAppearanceDidChange(isDark: true)
        XCTAssertEqual(store.theme, .dark)
        store.systemAppearanceDidChange(isDark: false)
        XCTAssertEqual(store.theme, .light)
        XCTAssertEqual(published, [.dark, .light])
        cancellable.cancel()
    }

    func testExplicitChoiceIgnoresSystemAppearance() {
        let store = makeSettings(defaults: makeDefaults(), systemIsDark: true)
        store.appearanceMode = .light
        XCTAssertEqual(store.theme, .light)
        store.systemAppearanceDidChange(isDark: false)
        store.systemAppearanceDidChange(isDark: true)
        XCTAssertEqual(store.theme, .light)

        store.appearanceMode = .dark
        store.systemAppearanceDidChange(isDark: false)
        XCTAssertEqual(store.theme, .dark)

        // Back to following the system picks up the change made meanwhile.
        store.appearanceMode = .system
        XCTAssertEqual(store.theme, .light)
    }

    func testAppearanceTitlesExistInAllLanguages() {
        for language in AppLanguage.allCases {
            let strings = AppStrings(language: language)
            let titles = AppearanceMode.allCases.map { strings.appearanceModeTitle($0) }
            XCTAssertEqual(Set(titles).count, 3, "\(language) needs three distinct titles")
            XCTAssertFalse(strings.appearanceHeader(titles[0]).isEmpty)
        }
        let korean = AppStrings(language: .korean)
        let english = AppStrings(language: .english)
        for mode in AppearanceMode.allCases {
            XCTAssertNotEqual(korean.appearanceModeTitle(mode), english.appearanceModeTitle(mode),
                              "Korean must not fall back to English for \(mode)")
        }
        XCTAssertNotEqual(korean.appearanceHeader("x"), english.appearanceHeader("x"))
    }

    // MARK: - Panels follow the theme without a restart

    func testPanelsSwitchAppearanceImmediately() throws {
        let fixture = try makeController(systemIsDark: true)
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let settings = fixture.settings

        XCTAssertEqual(controller.drawerPanel.appearance?.name, .darkAqua)
        XCTAssertEqual(controller.edgeHandlePanelForTesting.appearance?.name, .darkAqua)

        settings.appearanceMode = .light
        XCTAssertEqual(controller.drawerPanel.appearance?.name, .aqua)
        XCTAssertEqual(controller.edgeHandlePanelForTesting.appearance?.name, .aqua)

        settings.appearanceMode = .system
        XCTAssertEqual(controller.drawerPanel.appearance?.name, .darkAqua)
        settings.systemAppearanceDidChange(isDark: false)
        XCTAssertEqual(controller.drawerPanel.appearance?.name, .aqua)
        XCTAssertEqual(controller.edgeHandlePanelForTesting.appearance?.name, .aqua)
    }

    // MARK: - Editing state survives a theme switch

    func testSwitchingThemeKeepsTextSelectionAndUndo() throws {
        let fixture = try makeHostedNotebook(text: "# 标题\n\n正文 **加粗** 和 `code`\n- [ ] 待办")
        defer { fixture.cleanup() }
        let textView = try XCTUnwrap(fixture.textView())

        textView.setSelectedRange(NSRange(location: textView.string.count, length: 0))
        textView.insertText("尾巴", replacementRange: textView.selectedRange())
        spin()
        XCTAssertEqual(textView.undoManager?.canUndo, true)

        let selection = NSRange(location: 6, length: 4)
        textView.setSelectedRange(selection)
        let textBefore = textView.string
        let storeTextBefore = fixture.store.text
        XCTAssertEqual(bodyColor(in: textView), NotchTheme.dark.editorTheme.bodyText)

        fixture.settings.appearanceMode = .light
        spin()

        XCTAssertEqual(textView.string, textBefore)
        XCTAssertEqual(fixture.store.text, storeTextBefore)
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertEqual(textView.undoManager?.canUndo, true)
        XCTAssertEqual(bodyColor(in: textView), NotchTheme.light.editorTheme.bodyText)
        XCTAssertEqual(textView.selectedTextAttributes[.backgroundColor] as? NSColor, NotchTheme.light.editorSelectionBackground)

        fixture.settings.appearanceMode = .dark
        spin()
        XCTAssertEqual(textView.string, textBefore)
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertEqual(textView.undoManager?.canUndo, true)
        XCTAssertEqual(bodyColor(in: textView), NotchTheme.dark.editorTheme.bodyText)

        textView.undoManager?.undo()
        spin()
        XCTAssertFalse(textView.string.contains("尾巴"), "undo history still points at the right text")
    }

    func testThemeSwitchWaitsUntilInputMethodCompositionEnds() throws {
        let fixture = try makeHostedNotebook(text: "正文")
        defer { fixture.cleanup() }
        let textView = try XCTUnwrap(fixture.textView())

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        spin()
        XCTAssertTrue(textView.hasMarkedText())

        fixture.settings.appearanceMode = .light
        spin()
        XCTAssertTrue(textView.hasMarkedText(), "composition must not be cancelled")
        XCTAssertEqual(textView.string, "正文ni")
        XCTAssertEqual(textView.markedRange(), NSRange(location: 2, length: 2))

        textView.insertText("你", replacementRange: textView.markedRange())
        spin()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "正文你")
        spin()
        XCTAssertEqual(fixture.store.text, "正文你")
        XCTAssertEqual(bodyColor(in: textView), NotchTheme.light.editorTheme.bodyText,
                       "the deferred theme lands once composition ends")
    }

    func testThemeSwitchRightAfterTypingKeepsTheTypedText() throws {
        let fixture = try makeHostedNotebook(text: "正文")
        defer { fixture.cleanup() }
        let textView = try XCTUnwrap(fixture.textView())

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.insertText("刚打的字", replacementRange: textView.selectedRange())
        // The store hears about typing on the next run-loop turn; switch before that.
        fixture.settings.appearanceMode = .light
        spin()

        XCTAssertEqual(textView.string, "正文刚打的字")
        XCTAssertEqual(fixture.store.text, "正文刚打的字")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 6, length: 0))
        XCTAssertEqual(bodyColor(in: textView), NotchTheme.light.editorTheme.bodyText)
    }

    // MARK: - Contrast

    func testBodyAndSecondaryTextMeetContrastOnBothThemes() {
        for theme in [NotchTheme.light, .dark] {
            let palette = theme.palette
            let editor = theme.editorTheme
            for surface in [palette.surfaceTop, palette.surfaceBottom, palette.floatingTop, palette.floatingBottom] {
                assertContrast(editor.bodyText, on: surface, theme, "body text")
                assertContrast(editor.mutedText, on: surface, theme, "secondary text")
            }
        }
    }

    func testLightThemeTextEverywhereMeetsContrast() {
        let palette = NotchTheme.light.palette
        let editor = NotchTheme.light.editorTheme
        let paper = [palette.surfaceTop, palette.surfaceBottom]

        for surface in paper {
            assertContrast(editor.link, on: surface, .light, "link")
            assertContrast(palette.placeholderText, on: surface, .light, "placeholder")
        }
        assertContrast(editor.inlineCodeText, on: editor.inlineCodeBackground, .light, "inline code")
        assertContrast(editor.highlightText, on: editor.highlightBackground, .light, "highlight")

        let code = NotchTheme.light.syntaxHighlighter
        let codeBackground = code.backgroundColor()
        for (name, color) in code.tokenColors {
            assertContrast(color, on: codeBackground, .light, "code \(name)")
        }

        // Footer: character count and icons at their resting opacity.
        for opacity in [0.28, 0.32, 0.40, 0.46, 0.76] {
            assertContrast(palette.foreground(opacity), on: palette.footerSurface, .light, "footer @\(opacity)")
        }
        assertContrast(palette.timerTint(paused: false, resting: false), on: palette.footerSurface, .light, "focus timer")
        assertContrast(palette.timerTint(paused: false, resting: true), on: palette.footerSurface, .light, "rest timer")
        assertContrast(palette.timerTint(paused: true, resting: false), on: palette.footerSurface, .light, "paused timer")

        // Note list, tooltip, slash menu.
        assertContrast(palette.listText, on: palette.popoverFill, .light, "list text")
        assertContrast(palette.listSecondaryText.opacity(palette.listSecondaryOpacity), on: palette.popoverFill, .light, "list shortcut")
        assertContrast(palette.accentText, on: palette.listSelectedBackground, .light, "selected list row")
        assertContrast(palette.tooltipText, on: palette.tooltipFill, .light, "tooltip")
        assertContrast(palette.foreground(0.82), on: palette.menuFill, .light, "slash title")
        assertContrast(palette.foreground(0.34), on: palette.menuFill, .light, "slash hint")
        for surface in paper {
            assertContrast(palette.accentText, on: surface, .light, "accent text")
        }
    }

    func testDarkThemeWebLinksUseAmberColorAndMeetContrast() throws {
        let editor = NotchTheme.dark.editorTheme
        let palette = NotchTheme.dark.palette
        let urlColor = try XCTUnwrap(editor.urlLinkColor, "Dark theme must specify urlLinkColor instead of falling back to system blue")
        XCTAssertEqual(urlColor, editor.link)
        for surface in [palette.surfaceTop, palette.surfaceBottom, palette.floatingTop, palette.floatingBottom] {
            assertContrast(urlColor, on: surface, .dark, "dark url link")
        }

        let fixture = try makeHostedNotebook(text: "访问 [官网](https://example.com) 查看说明")
        defer { fixture.cleanup() }
        let textView = try XCTUnwrap(fixture.textView())
        let tlm = try XCTUnwrap(textView.textLayoutManager)
        let tcs = try XCTUnwrap(tlm.textContentManager as? NSTextContentStorage)
        let linkOffset = (textView.string as NSString).range(of: "官网").location
        XCTAssertNotEqual(linkOffset, NSNotFound)
        let linkLocation = try XCTUnwrap(tcs.location(tcs.documentRange.location, offsetBy: linkOffset))
        let rendered = tlm.delegate?.textLayoutManager?(
            tlm,
            renderingAttributesForLink: URL(string: "https://example.com")!,
            at: linkLocation,
            defaultAttributes: [.foregroundColor: NSColor.linkColor]
        )
        let renderedColor = try XCTUnwrap(rendered?[.foregroundColor] as? NSColor)
        XCTAssertEqual(renderedColor, urlColor)
    }

    // MARK: - Helpers

    private func assertContrast(
        _ foreground: Color,
        on background: Color,
        _ theme: NotchTheme,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertContrast(NSColor(foreground), on: NSColor(background), theme, label, file: file, line: line)
    }

    private func assertContrast(
        _ foreground: NSColor,
        on background: Color,
        _ theme: NotchTheme,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertContrast(foreground, on: NSColor(background), theme, label, file: file, line: line)
    }

    private func assertContrast(
        _ foreground: NSColor,
        on background: NSColor,
        _ theme: NotchTheme,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ratio = ContrastMath.ratio(foreground, on: background)
        XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(theme) \(label): \(String(format: "%.2f", ratio)):1",
                                    file: file, line: line)
    }

    private func bodyColor(in textView: NSTextView) -> NSColor? {
        guard let storage = textView.textStorage, storage.length > 0 else { return nil }
        let plain = (storage.string as NSString).range(of: "正文")
        let location = plain.location == NSNotFound ? 0 : plain.location
        return storage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor
    }

    private func spin(_ seconds: TimeInterval = 0.25) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppearanceThemeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            UserDefaults.removeTestSuiteAndPlist(named: suiteName)
        }
        return defaults
    }

    private func makeSettings(defaults: UserDefaults, systemIsDark: Bool = true) -> AppSettingsStore {
        AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: ThemeSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: ThemeLaunchAtLoginStub(),
            systemAppearanceIsDark: systemIsDark
        )
    }

    private struct ControllerFixture {
        let controller: NotchPanelController
        let settings: AppSettingsStore
        let cleanup: @MainActor () -> Void
    }

    private func makeController(systemIsDark: Bool) throws -> ControllerFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppearanceTheme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeDefaults()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        let settings = makeSettings(defaults: defaults, systemIsDark: systemIsDark)
        let controller = NotchPanelController(
            store: store,
            settingsStore: settings,
            fileShelfStore: FileShelfStore(defaults: defaults),
            startsIPCServer: false,
            startsEventMonitoring: false,
            pointerLocationProvider: { .zero },
            pressedMouseButtonsProvider: { 0 }
        )
        return ControllerFixture(controller: controller, settings: settings) {
            controller.flush()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private struct NotebookFixture {
        let store: NoteStore
        let settings: AppSettingsStore
        let window: NSWindow
        let cleanup: @MainActor () -> Void

        func textView() -> NSTextView? {
            window.contentView?.firstSubview(ofType: NSTextView.self)
        }
    }

    private func makeHostedNotebook(text: String) throws -> NotebookFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppearanceThemeEditor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let defaults = makeDefaults()
        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let settings = makeSettings(defaults: defaults, systemIsDark: true)
        settings.appearanceMode = .dark
        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1
        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32)
        )
        let view = NotebookView(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir.appendingPathComponent("images")),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: layout
        )
        .frame(width: layout.expandedSize.width, height: layout.expandedSize.height)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: layout.expandedSize)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        spin(0.5)
        return NotebookFixture(store: store, settings: settings, window: window) {
            window.contentView = nil
            store.flush(waitForDisk: true)
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

/// WCAG 2 relative-luminance contrast, compositing translucent colors over the background.
enum ContrastMath {
    static func ratio(_ foreground: NSColor, on background: NSColor) -> Double {
        let bg = components(background)
        let fg = components(foreground)
        let mixed = (0..<3).map { fg.rgb[$0] * fg.alpha + bg.rgb[$0] * (1 - fg.alpha) }
        let a = luminance(mixed), b = luminance(bg.rgb)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func components(_ color: NSColor) -> (rgb: [Double], alpha: Double) {
        let c = color.usingColorSpace(.sRGB) ?? color
        return ([Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)], Double(c.alphaComponent))
    }

    private static func luminance(_ rgb: [Double]) -> Double {
        let lin = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
    }
}

private extension NSView {
    func firstSubview<T: NSView>(ofType type: T.Type) -> T? {
        if let match = self as? T { return match }
        for subview in subviews {
            if let match = subview.firstSubview(ofType: type) { return match }
        }
        return nil
    }
}

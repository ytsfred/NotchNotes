import AppKit
import Foundation
import MarkdownEngine
import NotchNotesCore
import SwiftUI
import Testing
@testable import NotchNotes

private final class FontTestLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
struct EditorFontResolverAndStyleTests {
    @Test func defaultsToHandwrittenAndFallsBackToSystemWhenUnavailable() {
        let resolvedMissing = EditorFontResolver.resolve(style: .handwritten) { _, _ in nil }
        #expect(resolvedMissing.isHandwrittenActive == false)
        #expect(resolvedMissing.fontSize == NoteMetrics.body)
        #expect(resolvedMissing.fontName == NSFont.systemFont(ofSize: NoteMetrics.body).fontName)

        let resolvedSystem = EditorFontResolver.resolve(style: .system)
        #expect(resolvedSystem.isHandwrittenActive == false)
        #expect(resolvedSystem.fontSize == NoteMetrics.body)

        if NSFont(name: "HannotateSC-W5", size: 15) != nil {
            let resolvedHandwritten = EditorFontResolver.resolve(style: .handwritten)
            #expect(resolvedHandwritten.isHandwrittenActive == true)
            #expect(resolvedHandwritten.fontName == "HannotateSC-W5")
            #expect(resolvedHandwritten.fontSize == NoteMetrics.body + 1.0)
        }
    }

    @Test func printPaperRenderingFollowsEditorFontStyleAcrossAllThreeStyles() throws {
        guard NSFont(name: "HannotateSC-W5", size: 15) != nil else { return }

        let fixedDate = Date(timeIntervalSince1970: 1_766_563_200)
        let sample = "# 周末露营\n正文 **加粗** *斜体* `code`\n- [ ] 待办项\n- [x] 已完成"

        for style in PaperStyle.allCases {
            let snapSystem = PaperSnapshot(markdown: sample, createdAt: fixedDate, style: style, fontStyle: .system)
            let snapHandwritten = PaperSnapshot(markdown: sample, createdAt: fixedDate, style: style, fontStyle: .handwritten)

            let sysFonts = PaperFontSet(snapshot: snapSystem)
            let hwFonts = PaperFontSet(snapshot: snapHandwritten)
            #expect(!sysFonts.isHandwrittenActive)
            #expect(hwFonts.isHandwrittenActive)
            #expect(hwFonts.bodyNSFont.fontName == "HannotateSC-W5")
            #expect(hwFonts.footerNSFont.fontName == "HannotateSC-W5")
            #expect(!sysFonts.bodyNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(sysFonts.inlineCodeNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(hwFonts.inlineCodeNSFont.fontDescriptor.symbolicTraits.contains(.monoSpace))

            let exportSystem = try #require(PrintPaperExporter.renderExport(snapshot: snapSystem))
            let exportHandwritten = try #require(PrintPaperExporter.renderExport(snapshot: snapHandwritten))
            #expect(exportSystem.pngData != exportHandwritten.pngData)
        }
    }

    @Test func markdownEditorAppliesHandwrittenHeadingBoldObliqueItalicAndKeepsMonospaceCode() throws {
        guard NSFont(name: "HannotateSC-W5", size: 15) != nil else { return }
        let sample = "# 标题\n正文 **粗体** *斜体* `code`"
        var text = sample
        let resolved = EditorFontResolver.resolve(style: .handwritten)
        let wrapper = NativeTextViewWrapper(
            text: Binding(get: { text }, set: { text = $0 }),
            configuration: .default,
            fontName: resolved.fontName,
            fontSize: resolved.fontSize,
            documentId: "handwritten-style-check"
        )
        let host = NSHostingView(rootView: wrapper)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        host.layoutSubtreeIfNeeded()

        func findTextView(_ view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(sub) { return found }
            }
            return nil
        }

        let tv = try #require(findTextView(host))
        let storage = try #require(tv.textStorage)
        let ns = storage.string as NSString

        let headingRange = ns.range(of: "标题")
        let headingFont = try #require(storage.attribute(.font, at: headingRange.location, effectiveRange: nil) as? NSFont)
        #expect(headingFont.fontName == "HannotateSC-W7")

        let bodyRange = ns.range(of: "正文")
        let bodyFont = try #require(storage.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont)
        #expect(bodyFont.fontName == "HannotateSC-W5")
        #expect(bodyFont.pointSize == EditorFontResolver.handwrittenBodySize)

        let boldRange = ns.range(of: "粗体")
        let boldFont = try #require(storage.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont)
        #expect(boldFont.fontName == "HannotateSC-W7")

        let italicRange = ns.range(of: "斜体")
        let italicFont = try #require(storage.attribute(.font, at: italicRange.location, effectiveRange: nil) as? NSFont)
        #expect(italicFont.matrix[2] > 1.0)

        let codeRange = ns.range(of: "code")
        let codeFont = try #require(storage.attribute(.font, at: codeRange.location, effectiveRange: nil) as? NSFont)
        #expect(codeFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
    }

    @Test func editorFontStyleSettingPersistsAndDefaultsToHandwritten() {
        let suite = "NotchNotesTests.FontSetting.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FontTestLaunchAtLoginStub()
        )
        #expect(initial.editorFontStyle == .handwritten)

        initial.editorFontStyle = .system
        let restored = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FontTestLaunchAtLoginStub()
        )
        #expect(restored.editorFontStyle == .system)

        restored.editorFontStyle = .handwritten
        let restoredBack = AppSettingsStore(
            defaults: defaults,
            launchAtLoginController: FontTestLaunchAtLoginStub()
        )
        #expect(restoredBack.editorFontStyle == .handwritten)
    }

    @Test func regularNoteTodosHaveNoPerTodoFocusHoverButton() throws {
        func collectAccessibilityStrings(_ element: AnyObject) -> [String] {
            var collected: [String] = []
            if let view = element as? NSView {
                if let label = view.accessibilityLabel(), !label.isEmpty { collected.append(label) }
                if let help = view.accessibilityHelp(), !help.isEmpty { collected.append(help) }
                if let tip = view.toolTip, !tip.isEmpty { collected.append(tip) }
                for sub in view.subviews {
                    collected.append(contentsOf: collectAccessibilityStrings(sub))
                }
            }
            return collected
        }

        let fixture = try ListEnterFixture.make(text: "- [ ] 写文章", theme: .dark, fontStyle: .handwritten, usePanel: true)
        defer { fixture.cleanup() }
        let noteMeta = collectAccessibilityStrings(fixture.window.contentView!)
        #expect(!noteMeta.contains(where: { $0.contains("开始专注") || $0.contains("Start Focus") }))
    }
}

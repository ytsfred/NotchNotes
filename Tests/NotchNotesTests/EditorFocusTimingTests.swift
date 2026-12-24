import AppKit
import Testing
@testable import NotchNotes

@MainActor
private final class TestFocusPanel: NSPanel {
    var simulatedVisible = true
    var simulatedCanBecomeKey = true
    private(set) var makeKeyAndOrderFrontCount = 0

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }

    override var isVisible: Bool { simulatedVisible }
    override var canBecomeKey: Bool { simulatedCanBecomeKey }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        makeKeyAndOrderFrontCount += 1
    }
}

@MainActor
@Suite(.serialized)
struct EditorFocusTimingTests {
    private func makeFixture(
        visible: Bool = true,
        canBecomeKey: Bool = true,
        initialText: String = "第一行\n第二行测试文本"
    ) -> (panel: TestFocusPanel, container: NSView, textView: NSTextView, state: EditorInteractionState) {
        _ = NSApplication.shared
        let frame = NSRect(x: -20000, y: -20000, width: 420, height: 240)
        let panel = TestFocusPanel(contentRect: frame)
        panel.simulatedVisible = visible
        panel.simulatedCanBecomeKey = canBecomeKey

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        let textView = NSTextView(frame: NSRect(origin: .zero, size: frame.size))
        textView.string = initialText
        container.addSubview(textView)
        panel.contentView = container

        let state = EditorInteractionState()
        return (panel, container, textView, state)
    }

    @Test func requestFocusFocusesImmediatelyWhenEditorAndVisibleWindowAreReady() {
        let fixture = makeFixture(visible: true, canBecomeKey: true)
        #expect(fixture.panel.firstResponder !== fixture.textView)

        fixture.state.requestFocus(searchingIn: fixture.container)

        // Must become first responder synchronously without waiting for the 50ms retry timer.
        #expect(fixture.panel.firstResponder === fixture.textView)
        #expect(fixture.panel.makeKeyAndOrderFrontCount == 1)
    }

    @Test func requestFocusDoesNotStealFocusDuringPassiveHoverPreview() async {
        let fixture = makeFixture(visible: true, canBecomeKey: false)

        fixture.state.requestFocus(searchingIn: fixture.container)
        try? await Task.sleep(for: .milliseconds(90))

        #expect(fixture.panel.makeKeyAndOrderFrontCount == 0)
        #expect(fixture.panel.firstResponder !== fixture.textView)
    }

    @Test func requestFocusFallsBackToRetryUntilEditorMounts() async {
        _ = NSApplication.shared
        let frame = NSRect(x: -20000, y: -20000, width: 420, height: 240)
        let panel = TestFocusPanel(contentRect: frame)
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        panel.contentView = container

        let state = EditorInteractionState()
        state.requestFocus(searchingIn: container)
        #expect(panel.firstResponder === panel)

        // Mount textView asynchronously, simulating first-ever lazy SwiftUI hosting.
        let textView = NSTextView(frame: NSRect(origin: .zero, size: frame.size))
        container.addSubview(textView)
        try? await Task.sleep(for: .milliseconds(120))

        #expect(panel.firstResponder === textView)
    }

    @Test func immediateFocusPreservesRestoredSelectionAndAllowsImmediateTyping() async {
        let fixture = makeFixture(visible: true, canBecomeKey: true, initialText: "你好世界，继续输入")
        let targetRange = NSRange(location: 4, length: 0)

        fixture.state.restoreSelection(targetRange, searchingIn: fixture.container, reveal: false)
        fixture.state.requestFocus(searchingIn: fixture.container)

        #expect(fixture.panel.firstResponder === fixture.textView)
        #expect(fixture.textView.selectedRange() == targetRange)

        // Typing immediately (before the 20ms delayed selection restore fires) must not be clobbered.
        let insertAt = fixture.textView.selectedRange()
        fixture.textView.textStorage?.replaceCharacters(in: insertAt, with: "！")
        fixture.textView.setSelectedRange(NSRange(location: insertAt.location + 1, length: 0))
        fixture.textView.didChangeText()

        try? await Task.sleep(for: .milliseconds(60))
        #expect(fixture.textView.string == "你好世界！，继续输入")
        #expect(fixture.textView.selectedRange() == NSRange(location: 5, length: 0))
    }

    @Test func immediateFocusPreservesActiveChineseIMEComposition() {
        let fixture = makeFixture(visible: true, canBecomeKey: true, initialText: "测试")
        fixture.state.requestFocus(searchingIn: fixture.container)
        #expect(fixture.panel.firstResponder === fixture.textView)

        fixture.textView.setSelectedRange(NSRange(location: 2, length: 0))
        fixture.textView.setMarkedText(
            "zhongwen",
            selectedRange: NSRange(location: 8, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(fixture.textView.hasMarkedText())

        // Calling requestFocus again while already focused & composing must not cancel marked text.
        fixture.state.requestFocus(searchingIn: fixture.container)
        #expect(fixture.textView.hasMarkedText())
        #expect(fixture.textView.markedRange() == NSRange(location: 2, length: 8))
        #expect(fixture.textView.string == "测试zhongwen")
    }
}

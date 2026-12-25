//
//  NativeTextView.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//
//  AppKit `NSTextView` subclass used by the markdown editor. Stored state
//  lives here; behavior is split across `NativeTextView+<Feature>.swift`
//  files in this folder (frame & overscroll, caret workarounds, click remap,
//  paste handling, drag-select boost, task checkbox, spelling policy).
//
//  Bottom-overscroll math lives in `BottomOverscrollPolicy.swift`.
//  Pasteboard image inspection lives in `PasteboardImageReader.swift`.
//

import AppKit
import UniformTypeIdentifiers

final class NativeTextView: NSTextView {
    // MARK: Frame & overscroll state
    var baseContentHeight: CGFloat = 0
    var activeBottomOverscroll: CGFloat = 0
    var isApplyingManagedFrameSize = false
    var suppressAutoRevealOnce: Bool = false

    // MARK: Configuration
    var configuration: MarkdownEditorConfiguration = .default {
        didSet {
            overscrollPercent = configuration.overscroll.percent
            maxOverscrollPoints = configuration.overscroll.maxPoints
            minOverscrollPoints = configuration.overscroll.minPoints
        }
    }
    var overscrollPercent: CGFloat = MarkdownEditorConfiguration.default.overscroll.percent
    var maxOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.maxPoints
    var minOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.minPoints

    // MARK: Editor wiring
    var onPasteImage: ((NSPasteboard) -> String?)?
    var onResignFirstResponder: (() -> Void)?
    var onEditingDisplayStateChange: ((_ hasVisibleContent: Bool, _ hasMarkedText: Bool) -> Void)?
    var suppressEditingDisplayStateNotifications: Bool = false
    weak var layoutBridge: LayoutBridge?
    var baseFont: NSFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)

    // MARK: Caret-workaround state
    var caretIndicatorObservation: NSKeyValueObservation?
    weak var observedCaretIndicator: NSView?
    var isApplyingCaretShift: Bool = false

    // MARK: Drag-select & IME list-return guard state
    var dragStartMouseScreenLoc: NSPoint?
    /// Tracks a list Return just handled by MarkdownLists so third-party IMEs
    /// (such as WeType's `appendListPrefixIfNeed`) cannot inject a stray `- ` / `• `
    /// right onto the newly created or exited line.
    var recentListReturn: (timestamp: TimeInterval, caret: Int)?
    var isPastingText: Bool = false
    private lazy var standaloneUndoManager = UndoManager()

    override var undoManager: UndoManager? {
        if let inherited = super.undoManager {
            return inherited
        }
        return allowsUndo ? standaloneUndoManager : nil
    }

    override func doCommand(by selector: Selector) {
        if (selector == #selector(NSResponder.insertNewline(_:))
            || selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))),
           hasMarkedText() {
            unmarkText()
            didChangeText()
            return
        }
        super.doCommand(by: selector)
    }

    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            notifyEditingDisplayState()
            onResignFirstResponder?()
        }
        return didResign
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Forward appearance changes to the embedder-supplied syntax highlighter
        // via the notification name it registered. The engine doesn't know any
        // app-specific notification names; this hook is opt-in per highlighter.
        if let name = configuration.services.syntaxHighlighter.appearanceDidChangeNotification {
            NotificationCenter.default.post(name: name, object: self)
        }
    }

    private func notifyEditingDisplayState() {
        guard !suppressEditingDisplayStateNotifications else { return }
        let marked = hasMarkedText()
        onEditingDisplayStateChange?(!string.isEmpty || marked, marked)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        notifyEditingDisplayState()
    }

    override func unmarkText() {
        super.unmarkText()
        notifyEditingDisplayState()
    }

    override func didChangeText() {
        super.didChangeText()
        notifyEditingDisplayState()
    }

    // AppKit doesn't fire textDidChange for setMarkedText mutations, so Apple's inline-prediction inserts the completion with base typingAttributes and heading lines flicker to body font; apply only the heading font to markedRange without destructively restyling the paragraph or wiping IME attributes.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        notifyEditingDisplayState()
        guard hasMarkedText(),
              let coord = delegate as? NativeTextViewCoordinator,
              let headingFont = coord.activeHeadingFontIfNeeded(in: self),
              let storage = textStorage else { return }
        let marked = markedRange()
        guard marked.location != NSNotFound,
              marked.length > 0,
              NSMaxRange(marked) <= storage.length else { return }
        storage.beginEditing()
        storage.addAttribute(.font, value: headingFont, range: marked)
        storage.endEditing()
    }

    deinit { caretIndicatorObservation?.invalidate() }
}

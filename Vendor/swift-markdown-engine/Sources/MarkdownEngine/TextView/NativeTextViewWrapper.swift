//
//  NativeTextViewWrapper.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// Brings the editor into SwiftUI and wires up the text view with the
// right setup, styling, and callbacks.
//
// Public selection / replacement value types live in
// `NativeTextViewSelectionTypes.swift`.
import SwiftUI
import AppKit

/// SwiftUI bridge for MarkdownEngine's AppKit-backed editor.
///
/// Wraps a TextKit 2 `NSTextView` inside an `NSScrollView` and exposes a
/// SwiftUI-friendly API of bindings (text, link state, replacement requests)
/// and callback closures (link clicks, caret movement, inline-selection and
/// code-block change notifications). All visual styling and external
/// dependencies are routed through ``MarkdownEditorConfiguration``.
public struct NativeTextViewWrapper: NSViewRepresentable {
    public typealias Coordinator = NativeTextViewCoordinator
    public typealias NSViewType = NSScrollView

    /// Two-way binding to the document text in storage form
    /// (`[[Name|<id>]]` for wiki-links). The engine keeps display and
    /// storage forms in sync internally.
    @Binding public var text: String
    /// Becomes `true` while the caret is inside a `[[Name]]` link's content
    /// range, so embedders can show a contextual UI (e.g. a popover).
    @Binding public var isWikiLinkActive: Bool
    /// Push a replacement into the editor by setting this to a non-nil value;
    /// the engine applies it on the next update and then clears the binding.
    @Binding public var pendingInlineReplacement: InlineReplacementRequest?
    /// The full editor configuration (theme + services + style toggles). Engine
    /// embedders construct this themselves and pass it in; the wrapper does
    /// not read UserDefaults or know about app-specific colors/services.
    public var configuration: MarkdownEditorConfiguration
    /// PostScript name of the base font used for body text.
    public var fontName: String
    /// Base font size in points. Headings, code blocks, and LaTeX are scaled
    /// off this value via ``MarkdownEditorConfiguration``.
    public var fontSize: CGFloat
    /// Opaque document identifier. Changing this invalidates undo history
    /// and resets per-document editor state. Set a stable, unique value
    /// per document when displaying multiple editors so pending
    /// replacements and undo stay scoped to each editor.
    public var documentId: String
    /// When `false` the editor renders read-only with no caret.
    public var customizeMenu: ((NSMenu, NSTextView, Int) -> Void)?
    public var isEditable: Bool
    /// Optional paste hook. Return a Markdown image-embed string (e.g.
    /// `"![[my-image]]"`) to insert at the caret, or `nil` to fall through
    /// to the system's default plain-text paste.
    public var onPasteImage: ((NSPasteboard) -> String?)?

    /// Fires when the user clicks a `[[Name]]` link. The argument is the
    /// resolved opaque identifier (or the display name when no resolver
    /// was supplied).
    public var onLinkClick: ((String) -> Void)?
    /// Fires whenever the caret rect inside an active wiki-link changes,
    /// so embedders can position a follow-the-caret UI.
    public var onCaretRectChange: ((CGRect) -> Void)?
    /// Fires when the caret enters or leaves a `[[Name]]` or `![[…]]`
    /// token. `nil` means the caret is no longer inside such a token.
    public var onInlineSelectionChange: ((InlineSelectionState?) -> Void)?
    /// Fires when the set of visible code blocks changes, so embedders can
    /// overlay copy buttons (see ``CodeBlockButton``).
    public var onCodeBlockSelectionChange: (([CodeBlockSelection]) -> Void)?
    /// Optional command-selector interceptor invoked at the top of
    /// `textView(_:doCommandBy:)`. Return `true` to consume the command.
    public var onCommandSelector: ((Selector) -> Bool)?
    /// Fires when the underlying `NSTextView` resigns first responder.
    public var onResignFirstResponder: (() -> Void)?
    /// Fires synchronously on `setMarkedText`, `unmarkText`, `insertText`, `didChangeText`, and
    /// `resignFirstResponder` with `(hasVisibleContent, hasMarkedText)` so embedders can update
    /// empty-state placeholders within the same screen refresh.
    public var onEditingDisplayStateChange: ((_ hasVisibleContent: Bool, _ hasMarkedText: Bool) -> Void)?
    /// Optional shared scroll-offset store so scroll positions persist across view unmount/remount
    /// and match offscreen swipe snapshots.
    public var scrollPositionStore: MarkdownScrollPositionStore?

    public init(
        text: Binding<String>,
        isWikiLinkActive: Binding<Bool> = .constant(false),
        pendingInlineReplacement: Binding<InlineReplacementRequest?> = .constant(nil),
        configuration: MarkdownEditorConfiguration = .default,
        fontName: String = "SF Pro",
        fontSize: CGFloat = 16,
        documentId: String = "default",
        isEditable: Bool = true,
        customizeMenu: ((NSMenu, NSTextView, Int) -> Void)? = nil,
        onPasteImage: ((NSPasteboard) -> String?)? = nil,
        onLinkClick: ((String) -> Void)? = nil,
        onCaretRectChange: ((CGRect) -> Void)? = nil,
        onInlineSelectionChange: ((InlineSelectionState?) -> Void)? = nil,
        onCodeBlockSelectionChange: (([CodeBlockSelection]) -> Void)? = nil,
        onCommandSelector: ((Selector) -> Bool)? = nil,
        onResignFirstResponder: (() -> Void)? = nil,
        onEditingDisplayStateChange: ((_ hasVisibleContent: Bool, _ hasMarkedText: Bool) -> Void)? = nil,
        scrollPositionStore: MarkdownScrollPositionStore? = nil
    ) {
        self._text = text
        self._isWikiLinkActive = isWikiLinkActive
        self._pendingInlineReplacement = pendingInlineReplacement
        self.configuration = configuration
        self.fontName = fontName
        self.fontSize = fontSize
        self.documentId = documentId
        self.isEditable = isEditable
        self.customizeMenu = customizeMenu
        self.onPasteImage = onPasteImage
        self.onLinkClick = onLinkClick
        self.onCaretRectChange = onCaretRectChange
        self.onInlineSelectionChange = onInlineSelectionChange
        self.onCodeBlockSelectionChange = onCodeBlockSelectionChange
        self.onCommandSelector = onCommandSelector
        self.onResignFirstResponder = onResignFirstResponder
        self.onEditingDisplayStateChange = onEditingDisplayStateChange
        self.scrollPositionStore = scrollPositionStore
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ClampedScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = configuration.scrollers.hasVerticalScroller
        scrollView.hasHorizontalScroller = configuration.scrollers.hasHorizontalScroller
        scrollView.autohidesScrollers = configuration.scrollers.autohidesScrollers
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(
            top: configuration.safeAreaInsets.top,
            left: configuration.safeAreaInsets.leading,
            bottom: configuration.safeAreaInsets.bottom,
            right: configuration.safeAreaInsets.trailing
        )

        // Let NSTextView auto-initialize its own TextKit 2 stack via init(frame:).
        let textView = NativeTextView(frame: .zero)

        // Configure the auto-created text container.
        guard let textContainer = textView.textContainer,
              let textLayoutManager = textView.textLayoutManager else {
            fatalError("NSTextView did not create a TextKit 2 stack on this OS version")
        }
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        textView.textContainerInset = NSSize(
            width: configuration.textInsets.horizontal,
            height: configuration.textInsets.vertical
        )
        textContainer.heightTracksTextView = false

        let layoutDelegate = MarkdownLayoutManagerDelegate()
        context.coordinator.layoutDelegate = layoutDelegate
        textLayoutManager.delegate = layoutDelegate
        textView.configuration = configuration
        textView.overscrollPercent = configuration.overscroll.percent
        textView.maxOverscrollPoints = configuration.overscroll.maxPoints
        textView.minOverscrollPoints = configuration.overscroll.minPoints
        context.coordinator.configuration = configuration
        textView.insertionPointColor = configuration.theme.bodyText
        textView.isEditable = isEditable
        textView.isSelectable = isEditable
        textView.isRichText = true
        let initialState = WikiLinkService.makeDisplayState(from: text)
        textView.string = initialState.display
        textView.delegate = context.coordinator
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.postsFrameChangedNotifications = true
        textView.autoresizingMask = [.width]
        textView.backgroundColor = .clear
        let font = NSFont(name: fontName, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
        textView.font = font
        textView.baseFont = font
        textView.allowsUndo = true
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.inlinePredictionType = .no
        if #available(macOS 15.0, *) {
            textView.mathExpressionCompletionType = .no
        }
        textView.onPasteImage = onPasteImage
        if #available(macOS 15.1, *) {
            textView.writingToolsBehavior = .complete
        }
        // Create TextKit 2 layout bridge
        let bridge = LayoutBridge(textLayoutManager)
        context.coordinator.layoutBridge = bridge
        textView.layoutBridge = bridge

        scrollView.documentView = textView
        // Force full-document layout at init so paragraph heights are known
        // upfront; otherwise TextKit 2 viewport layout causes scroll drift.
        textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)

        let initialScrollY = scrollPositionStore?.scrollY(for: documentId) ?? -scrollView.contentInsets.top
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: initialScrollY))
        scrollView.clampToInsets()
        scrollView.reflectScrolledClipView(scrollView.contentView)

        context.coordinator.textView = textView
        context.coordinator.scrollPositionStore = scrollPositionStore
        if let savedY = scrollPositionStore?.scrollY(for: documentId) {
            context.coordinator.scrollYByDocumentID[documentId] = savedY
        }
        context.coordinator.wikiLinkMetadata = initialState.metadata
        context.coordinator.onCaretRectChange = onCaretRectChange
        context.coordinator.onInlineSelectionChange = onInlineSelectionChange
        context.coordinator.onCodeBlockSelectionChange = onCodeBlockSelectionChange
        context.coordinator.customizeMenu = customizeMenu
        context.coordinator.onCommandSelector = onCommandSelector
        context.coordinator.onResignFirstResponder = onResignFirstResponder
        context.coordinator.onEditingDisplayStateChange = onEditingDisplayStateChange
        textView.onResignFirstResponder = { [weak coordinator = context.coordinator] in
            coordinator?.onResignFirstResponder?()
        }
        textView.onEditingDisplayStateChange = { [weak coordinator = context.coordinator] hasVisibleContent, hasMarkedText in
            coordinator?.onEditingDisplayStateChange?(hasVisibleContent, hasMarkedText)
        }

        textView.recalcOverscroll(for: scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        var lastObservedViewportWidth = scrollView.contentView.bounds.width
        context.coordinator.viewportObservers.forEach(NotificationCenter.default.removeObserver(_:))
        context.coordinator.viewportObservers.removeAll()
        let frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView.contentView,
            queue: nil
        ) { [weak scrollView, weak textView, weak coordinator = context.coordinator] _ in
            guard let scrollView, let textView, let coordinator else { return }
            // Refresh code-block overlays only on real viewport width changes, not on TextKit height-only echoes during typing.
            let newWidth = scrollView.contentView.bounds.width
            let widthChanged = abs(newWidth - lastObservedViewportWidth) > 0.5
            if widthChanged {
                lastObservedViewportWidth = newWidth
                scrollView.markContentHeightDirty()
                coordinator.didEnsureLayoutForCurrentDocument = false
                coordinator.updateCodeBlockSelection(textView: textView)
            }
            // Only react with overscroll recalc when the viewport itself resizes
            // (window resize). Without this guard, TextKit-induced textView frame
            // changes echo back here and re-trigger recalcOverscroll, causing a
            // 149pt height oscillation after clicks.
            guard abs(textView.frame.height - scrollView.contentView.bounds.height) > 1 else { return }
            textView.recalcOverscroll(for: scrollView, useCachedBaseHeight: !widthChanged)
            scrollView.clampToInsets()
        }
        let boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: nil
        ) { [weak scrollView, weak textView, weak coordinator = context.coordinator] _ in
            guard let scrollView, let textView, let coordinator else { return }
            textView.ensureVisibleLayout()
            if coordinator.isWritingToolsActive {
                coordinator.fixWritingToolsChildWindowIfNeeded(textView: textView)
            }
            scrollView.clampToInsets()
            if let docID = coordinator.documentId {
                let currentY = scrollView.contentView.bounds.origin.y
                coordinator.scrollYByDocumentID[docID] = currentY
                MainActor.assumeIsolated {
                    coordinator.scrollPositionStore?.setScrollY(currentY, for: docID)
                }
            }
            coordinator.refreshActiveLinkCaretRect()
            coordinator.updateCodeBlockSelection(textView: textView)
        }
        context.coordinator.viewportObservers = [frameObserver, boundsObserver]
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller?.controlSize = .small
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        context.coordinator.customizeMenu = customizeMenu
        context.coordinator.onCommandSelector = onCommandSelector
        context.coordinator.onResignFirstResponder = onResignFirstResponder
        context.coordinator.onEditingDisplayStateChange = onEditingDisplayStateChange

        let isNodeSwitch = context.coordinator.documentId != documentId
        context.coordinator.scrollPositionStore = scrollPositionStore
        let restoredScrollY: CGFloat? = {
            guard isNodeSwitch else {
                if !context.coordinator.didInitialFormatting,
                   let savedY = scrollPositionStore?.scrollY(for: documentId) {
                    return savedY
                }
                return nil
            }
            if let previousDocumentID = context.coordinator.documentId {
                let prevY = nsView.contentView.bounds.origin.y
                context.coordinator.scrollYByDocumentID[previousDocumentID] = prevY
                scrollPositionStore?.setScrollY(prevY, for: previousDocumentID)
            }
            return scrollPositionStore?.scrollY(for: documentId)
                ?? context.coordinator.scrollYByDocumentID[documentId]
                ?? -nsView.contentInsets.top
        }()
        let wtActive: Bool = {
            if #available(macOS 15.0, *), textView.isWritingToolsActive { return true }
            return context.coordinator.isWritingToolsActive
        }()

        if wtActive && isNodeSwitch {
            // User switched files while Writing Tools was active — discard the
            // WT session so it doesn't overwrite the wrong node.
            // Keep wtStartDocumentId so textViewWritingToolsDidEnd can detect the
            // node mismatch and discard the results.
            context.coordinator.isWritingToolsActive = false
        } else if wtActive {
            // WT active on the same node — don't interfere with the session.
            return
        }

        if let bottomTextView = nsView.documentView as? NativeTextView {
            bottomTextView.onPasteImage = onPasteImage
        }
        if nsView.hasVerticalScroller != configuration.scrollers.hasVerticalScroller {
            nsView.hasVerticalScroller = configuration.scrollers.hasVerticalScroller
        }
        if nsView.hasHorizontalScroller != configuration.scrollers.hasHorizontalScroller {
            nsView.hasHorizontalScroller = configuration.scrollers.hasHorizontalScroller
        }
        if nsView.autohidesScrollers != configuration.scrollers.autohidesScrollers {
            nsView.autohidesScrollers = configuration.scrollers.autohidesScrollers
        }
        let desiredTextInset = NSSize(
            width: configuration.textInsets.horizontal,
            height: configuration.textInsets.vertical
        )
        if textView.textContainerInset != desiredTextInset {
            textView.textContainerInset = desiredTextInset
            (nsView as? ClampedScrollView)?.markContentHeightDirty()
        }
        // Refresh services/theme when the embedder hands us a new configuration
        // (e.g. when the available wiki-link targets change). Cheap pointer-/
        // value-based comparison; full equality isn't required because the
        // embedder is the source of truth.
        if context.coordinator.configuration.services.images.fingerprint()
            != configuration.services.images.fingerprint() {
            context.coordinator.configuration.services = configuration.services
            (nsView.documentView as? NativeTextView)?.configuration.services = configuration.services
        }
        if context.coordinator.configuration.locale != configuration.locale {
            context.coordinator.configuration.locale = configuration.locale
            (nsView.documentView as? NativeTextView)?.configuration.locale = configuration.locale
        }
        let editingChanged = textView.isEditable != isEditable
        let currentTheme = context.coordinator.configuration.theme
        let nextTheme = configuration.theme
        let themeChanged = currentTheme.bodyText != nextTheme.bodyText
            || currentTheme.blockquoteAccent != nextTheme.blockquoteAccent
            || currentTheme.isCircularCheckbox != nextTheme.isCircularCheckbox
        if themeChanged {
            context.coordinator.configuration = configuration
            (nsView.documentView as? NativeTextView)?.configuration = configuration
        }
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
        if textView.isSelectable != isEditable {
            textView.isSelectable = isEditable
        }
        let targetCaretColor = isEditable ? context.coordinator.configuration.theme.bodyText : .clear
        if textView.insertionPointColor != targetCaretColor {
            textView.insertionPointColor = targetCaretColor
        }
        let fontChanged = (context.coordinator.fontName != fontName) || (context.coordinator.fontSize != fontSize)
        if let pendingInlineReplacement {
            if pendingInlineReplacement.documentId == documentId,
               context.coordinator.lastAppliedInlineReplacementID != pendingInlineReplacement.id {
                context.coordinator.applyInlineReplacement(pendingInlineReplacement, to: textView)
            }
            DispatchQueue.main.async {
                if self.pendingInlineReplacement?.id == pendingInlineReplacement.id {
                    self.pendingInlineReplacement = nil
                }
            }
            return
        }
        if context.coordinator.didInitialFormatting
            && context.coordinator.lastSyncedText == text
            && !fontChanged
            && !editingChanged
            && !themeChanged
            && !isNodeSwitch {
            return
        }
        if fontChanged {
            context.coordinator.didInitialFormatting = false
        }
        let nativeTextView = nsView.documentView as? NativeTextView
        nativeTextView?.suppressEditingDisplayStateNotifications = true
        defer { nativeTextView?.suppressEditingDisplayStateNotifications = false }
        if isNodeSwitch {
            if textView.hasMarkedText() {
                textView.unmarkText()
            }
            context.coordinator.documentId = documentId
            textView.undoManager?.removeAllActions()
            context.coordinator.didInitialFormatting = false
            context.coordinator.didEnsureLayoutForCurrentDocument = false
            context.coordinator.resetImageEmbedState()
        }

        let font = NSFont(name: fontName, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
        textView.font = font
        if let tv = nsView.documentView as? NativeTextView {
            tv.baseFont = font
        }

        // Sync coordinator's font fields BEFORE the rebuild so the helper
        // reads the current values from the View struct.
        context.coordinator.fontName = fontName
        context.coordinator.fontSize = fontSize
        context.coordinator.rebuildTextStorageAndStyle(
            textView,
            from: text,
            invalidateLayout: isNodeSwitch || !context.coordinator.didInitialFormatting
        )
        if let tv = nsView.documentView as? NativeTextView {
            tv.recalcOverscroll(for: nsView)
            (nsView as? ClampedScrollView)?.markContentHeightDirty()
            (nsView as? ClampedScrollView)?.clampToInsets()
        }
        if let restoredScrollY {
            nsView.contentView.scroll(
                to: NSPoint(
                    x: nsView.contentView.bounds.origin.x,
                    y: restoredScrollY
                )
            )
            nsView.reflectScrolledClipView(nsView.contentView)
            (nsView as? ClampedScrollView)?.clampToInsets()
        }
        DispatchQueue.main.async {
            if let tv = nsView.documentView as? NativeTextView {
                context.coordinator.updateCodeBlockSelection(textView: tv)
            }
        }

        context.coordinator.onCaretRectChange = onCaretRectChange
        context.coordinator.onInlineSelectionChange = onInlineSelectionChange
        context.coordinator.onCodeBlockSelectionChange = onCodeBlockSelectionChange
        context.coordinator.didInitialFormatting = true
    }

    public func makeCoordinator() -> Coordinator {
        let coordinator = NativeTextViewCoordinator(
            text: $text,
            fontName: fontName,
            fontSize: fontSize,
            isWikiLinkActive: $isWikiLinkActive,
            onLinkClick: onLinkClick,
            onInlineSelectionChange: onInlineSelectionChange
        )
        coordinator.documentId = documentId
        coordinator.configuration = configuration
        coordinator.onCodeBlockSelectionChange = onCodeBlockSelectionChange
        coordinator.onCommandSelector = onCommandSelector
        return coordinator
    }
}

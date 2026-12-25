import AppKit
import SwiftUI

/// Shared scroll-offset store so note scroll positions persist across view unmount/remount
/// (for example switching from a scrolled note to the Today page and back) and so offscreen
/// swipe snapshots render at the exact scroll offset the live editor will land on.
@MainActor
public final class MarkdownScrollPositionStore {
    public private(set) var scrollYByDocumentID: [String: CGFloat] = [:]

    public init() {}

    public func scrollY(for documentId: String) -> CGFloat? {
        scrollYByDocumentID[documentId]
    }

    public func setScrollY(_ y: CGFloat, for documentId: String) {
        let resolved = y.isFinite ? y : 0
        scrollYByDocumentID[documentId] = resolved
    }
}

/// Reusable offscreen Markdown editor renderer that uses the exact same `ClampedScrollView`,
/// `NativeTextView`, `NativeTextViewCoordinator`, and TextKit 2 styling pipeline as
/// `NativeTextViewWrapper`, producing Retina-scale transparent RGBA `NSImage` snapshots
/// pixel-identical to the live editor.
@MainActor
public final class MarkdownOffscreenRenderer {
    private var offscreenWindow: NSWindow?
    private var scrollView: ClampedScrollView?
    private var textView: NativeTextView?
    private var coordinator: NativeTextViewCoordinator?
    private var storageText: String = ""
    private var isWikiLinkActive: Bool = false

    public init() {}

    public func renderSnapshot(
        text: String,
        documentId: String,
        configuration: MarkdownEditorConfiguration,
        fontName: String,
        fontSize: CGFloat,
        size: CGSize,
        scale: CGFloat,
        appearance: NSAppearance?,
        scrollY: CGFloat,
        selectedRange: NSRange = NSRange(location: NSNotFound, length: 0),
        placeholder: (text: String, font: NSFont, color: NSColor, horizontalInset: CGFloat, verticalInset: CGFloat)? = nil
    ) -> NSImage? {
        guard size.width > 1, size.height > 1 else { return nil }
        let effectiveScale = max(1, scale)
        let (window, scrollView, textView, coordinator) = ensureStack(
            configuration: configuration,
            fontName: fontName,
            fontSize: fontSize,
            size: size
        )

        if let appearance {
            window.appearance = appearance
            scrollView.appearance = appearance
            textView.appearance = appearance
        }

        if abs(window.frame.size.width - size.width) > 0.5 || abs(window.frame.size.height - size.height) > 0.5 {
            window.setContentSize(size)
        }
        let targetFrame = NSRect(origin: .zero, size: size)
        if scrollView.frame != targetFrame {
            scrollView.frame = targetFrame
        }

        scrollView.hasVerticalScroller = configuration.scrollers.hasVerticalScroller
        scrollView.hasHorizontalScroller = configuration.scrollers.hasHorizontalScroller
        scrollView.autohidesScrollers = configuration.scrollers.autohidesScrollers
        scrollView.contentInsets = NSEdgeInsets(
            top: configuration.safeAreaInsets.top,
            left: configuration.safeAreaInsets.leading,
            bottom: configuration.safeAreaInsets.bottom,
            right: configuration.safeAreaInsets.trailing
        )

        textView.textContainerInset = NSSize(
            width: configuration.textInsets.horizontal,
            height: configuration.textInsets.vertical
        )
        textView.configuration = configuration
        textView.overscrollPercent = configuration.overscroll.percent
        textView.maxOverscrollPoints = configuration.overscroll.maxPoints
        textView.minOverscrollPoints = configuration.overscroll.minPoints
        textView.insertionPointColor = .clear

        let font = NSFont(name: fontName, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
        textView.font = font
        textView.baseFont = font

        coordinator.documentId = documentId
        coordinator.configuration = configuration
        coordinator.fontName = fontName
        coordinator.fontSize = fontSize
        coordinator.didInitialFormatting = false
        coordinator.didEnsureLayoutForCurrentDocument = false
        coordinator.resetImageEmbedState()
        storageText = text

        // Match live NativeTextViewWrapper update sequence inside the target appearance
        // so dynamic NSColors resolve identically to the live panel.
        let renderWork: () -> NSImage? = {
            scrollView.layoutSubtreeIfNeeded()
            if abs(textView.frame.width - scrollView.contentView.bounds.width) > 0.5 {
                textView.setFrameSize(NSSize(width: scrollView.contentView.bounds.width, height: max(textView.frame.height, size.height)))
            }

            if selectedRange.location != NSNotFound {
                let displayText = WikiLinkService.makeDisplayState(from: text).display
                textView.isEditable = true
                textView.isSelectable = true
                textView.insertionPointColor = .clear
                // Detach coordinator while priming text/selection before rebuildTextStorageAndStyle
                // so setSelectedRange does not trigger a redundant full parse + restyle pass.
                textView.delegate = nil
                if textView.string != displayText {
                    textView.string = displayText
                }
                let maxLen = (displayText as NSString).length
                let loc = min(max(selectedRange.location, 0), maxLen)
                let len = min(max(selectedRange.length, 0), maxLen - loc)
                textView.setSelectedRange(NSRange(location: loc, length: len))
                textView.delegate = coordinator
            } else {
                textView.isEditable = false
                textView.isSelectable = false
            }

            let targetY = scrollY.isFinite ? scrollY : -scrollView.contentInsets.top
            coordinator.rebuildTextStorageAndStyle(
                textView,
                from: text,
                invalidateLayout: true,
                ensureFullLayout: targetY > 1
            )
            coordinator.didInitialFormatting = true

            if targetY > 1 {
                if let tlm = textView.textLayoutManager {
                    tlm.ensureLayout(for: tlm.documentRange)
                }
                textView.recalcOverscroll(for: scrollView, targetWidth: scrollView.contentView.bounds.width)
                scrollView.clampToInsets()
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                scrollView.clampToInsets()
            } else {
                // At scrollY == 0, lay out only the visible viewport so 100+ line notes render fast.
                textView.ensureVisibleLayout()
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            textView.ensureVisibleLayout()
            scrollView.layoutSubtreeIfNeeded()

            // Hide overlay scrollers completely so snapshots match the resting editor cleanly.
            scrollView.verticalScroller?.alphaValue = 0
            scrollView.horizontalScroller?.alphaValue = 0

            let pxW = max(1, Int((size.width * effectiveScale).rounded()))
            let pxH = max(1, Int((size.height * effectiveScale).rounded()))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                return nil
            }
            rep.size = size
            scrollView.cacheDisplay(in: scrollView.bounds, to: rep)

            if text.isEmpty, let placeholder {
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = ctx
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: placeholder.font,
                        .foregroundColor: placeholder.color
                    ]
                    let drawPoint = NSPoint(
                        x: placeholder.horizontalInset,
                        y: size.height - placeholder.verticalInset - placeholder.font.ascender + placeholder.font.descender
                    )
                    (placeholder.text as NSString).draw(at: drawPoint, withAttributes: attrs)
                    NSGraphicsContext.restoreGraphicsState()
                }
            }

            let image = NSImage(size: size)
            image.addRepresentation(rep)
            return image
        }

        if let appearance {
            var result: NSImage?
            appearance.performAsCurrentDrawingAppearance {
                result = renderWork()
            }
            return result
        }
        return renderWork()
    }

    private func ensureStack(
        configuration: MarkdownEditorConfiguration,
        fontName: String,
        fontSize: CGFloat,
        size: CGSize
    ) -> (NSWindow, ClampedScrollView, NativeTextView, NativeTextViewCoordinator) {
        if let offscreenWindow, let scrollView, let textView, let coordinator {
            return (offscreenWindow, scrollView, textView, coordinator)
        }

        let scroll = ClampedScrollView(frame: NSRect(origin: .zero, size: size))
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = configuration.scrollers.hasVerticalScroller
        scroll.hasHorizontalScroller = configuration.scrollers.hasHorizontalScroller
        scroll.autohidesScrollers = configuration.scrollers.autohidesScrollers
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller?.controlSize = .small

        let tv = NativeTextView(frame: NSRect(origin: .zero, size: size))
        guard let textContainer = tv.textContainer,
              let textLayoutManager = tv.textLayoutManager else {
            fatalError("NSTextView did not create a TextKit 2 stack")
        }
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        textContainer.heightTracksTextView = false

        let textBinding = Binding<String>(
            get: { [weak self] in self?.storageText ?? "" },
            set: { [weak self] in self?.storageText = $0 }
        )
        let wikiBinding = Binding<Bool>(
            get: { [weak self] in self?.isWikiLinkActive ?? false },
            set: { [weak self] in self?.isWikiLinkActive = $0 }
        )

        let coord = NativeTextViewCoordinator(
            text: textBinding,
            fontName: fontName,
            fontSize: fontSize,
            isWikiLinkActive: wikiBinding,
            onLinkClick: nil,
            onInlineSelectionChange: nil
        )
        let layoutDelegate = MarkdownLayoutManagerDelegate()
        coord.layoutDelegate = layoutDelegate
        textLayoutManager.delegate = layoutDelegate
        let bridge = LayoutBridge(textLayoutManager)
        coord.layoutBridge = bridge
        tv.layoutBridge = bridge
        tv.delegate = coord
        tv.isEditable = false
        tv.isSelectable = false
        tv.isRichText = true
        tv.isVerticallyResizable = true
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.autoresizingMask = [.width]
        tv.backgroundColor = .clear
        tv.drawsBackground = false
        tv.allowsUndo = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.inlinePredictionType = .no
        if #available(macOS 15.0, *) {
            tv.mathExpressionCompletionType = .no
        }
        coord.textView = tv
        scroll.documentView = tv

        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.contentView = scroll

        self.offscreenWindow = window
        self.scrollView = scroll
        self.textView = tv
        self.coordinator = coord
        return (window, scroll, tv, coord)
    }
}

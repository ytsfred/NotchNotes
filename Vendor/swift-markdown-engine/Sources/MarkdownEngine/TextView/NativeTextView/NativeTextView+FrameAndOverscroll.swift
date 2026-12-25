//
//  NativeTextView+FrameAndOverscroll.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Frame-size management, content-height measurement (TextKit-2 last-fragment
//  + end-segment pattern), bottom-overscroll application, and transient-shrink
//  scroll-position restoration.
//

import AppKit

extension NativeTextView {
    /// Real content height including overscroll, excluding the click-below-text inflation.
    var scrollableContentHeight: CGFloat {
        max(ceil(baseContentHeight + activeBottomOverscroll), 0)
    }

    func recalcOverscroll(
        for scrollView: NSScrollView,
        targetWidth: CGFloat? = nil,
        useCachedBaseHeight: Bool = false,
        debugTag: String = "?"
    ) {
        _ = debugTag
        scrollView.contentInsets.bottom = 0

        let lineHeight = layoutBridgeDefaultLineHeight(for: self.baseFont, using: layoutBridge)
        let measured: CGFloat
        if useCachedBaseHeight && baseContentHeight > 0 {
            measured = baseContentHeight
        } else {
            measured = measuredBaseContentHeight(minimumHeight: lineHeight)
        }
        let visibleHeight = scrollView.contentView.bounds.height
        let policy = BottomOverscrollPolicy(
            overscrollPercent: overscrollPercent,
            minOverscrollPoints: minOverscrollPoints,
            maxOverscrollPoints: maxOverscrollPoints,
            activationStartFraction: configuration.overscroll.activationStartFraction,
            activationRangeFraction: configuration.overscroll.activationRangeFraction
        )
        let resolvedOverscroll = policy.activeOverscroll(
            baseContentHeight: measured,
            visibleHeight: visibleHeight,
            lineHeight: lineHeight
        )

        let baseHeightChanged = abs(measured - baseContentHeight) > 0.5
        let overscrollChanged = abs(resolvedOverscroll - activeBottomOverscroll) > 0.5
        guard baseHeightChanged || overscrollChanged else { return }
        baseContentHeight = measured
        activeBottomOverscroll = resolvedOverscroll
        applyManagedFrameSize(width: targetWidth ?? frame.size.width)
    }

    func measuredBaseContentHeight(minimumHeight: CGFloat) -> CGFloat {
        let minimumContentHeight = ceil(max(minimumHeight, 0) + (textContainerInset.height * 2))
        guard let textLayoutManager else { return minimumContentHeight }

        let documentEnd = textLayoutManager.documentRange.endLocation

        // Anchor: ensure the last fragment is laid out (also gives a max-Y fallback
        // in case `enumerateTextSegments` misses the trailing extra-line fragment).
        var fragmentMaxY: CGFloat = 0
        textLayoutManager.enumerateTextLayoutFragments(
            from: documentEnd,
            options: [.reverse, .ensuresLayout, .ensuresExtraLineFragment]
        ) { fragment in
            fragmentMaxY = fragment.layoutFragmentFrame.maxY
            return false
        }

        // End-segment maxY = authoritative document height in TextKit 2.
        let segmentRange = NSTextRange(location: documentEnd)
        textLayoutManager.ensureLayout(for: segmentRange)
        var segmentMaxY: CGFloat = 0
        textLayoutManager.enumerateTextSegments(
            in: segmentRange,
            type: .standard,
            options: .middleFragmentsExcluded
        ) { _, rect, _, _ in
            segmentMaxY = max(segmentMaxY, rect.maxY)
            return true
        }

        let rawHeight = max(segmentMaxY, fragmentMaxY)
        let measuredHeight = ceil(rawHeight + (textContainerInset.height * 2))
        return max(measuredHeight, minimumContentHeight)
    }

    func applyManagedFrameSize(width: CGFloat) {
        let contentHeight = max(ceil(baseContentHeight + activeBottomOverscroll), 0)
        let scrollViewHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        let targetSize = NSSize(
            width: max(width, 0),
            height: max(contentHeight, scrollViewHeight)
        )
        guard abs(targetSize.width - frame.size.width) > 0.5 || abs(targetSize.height - frame.size.height) > 0.5 else {
            return
        }
        isApplyingManagedFrameSize = true
        super.setFrameSize(targetSize)
        isApplyingManagedFrameSize = false
    }

    override func setFrameSize(_ newSize: NSSize) {
        if isApplyingManagedFrameSize {
            super.setFrameSize(newSize)
            return
        }

        guard let scrollView = enclosingScrollView else {
            baseContentHeight = max(newSize.height, 0)
            super.setFrameSize(newSize)
            return
        }

        let widthChanged = abs(newSize.width - frame.size.width) > 0.5
        if widthChanged {
            (scrollView as? ClampedScrollView)?.markContentHeightDirty()
            isApplyingManagedFrameSize = true
            super.setFrameSize(NSSize(width: newSize.width, height: frame.size.height))
            isApplyingManagedFrameSize = false
        }

        recalcOverscroll(
            for: scrollView,
            targetWidth: newSize.width,
            debugTag: "setFrameSize"
        )
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        if suppressAutoRevealOnce {
            suppressAutoRevealOnce = false
            return
        }
        super.scrollRangeToVisible(range)
    }

    /// Force TextKit 2 to lay out all fragments within the current visible rect.
    func ensureVisibleLayout() {
        guard let tlm = textLayoutManager else { return }
        let visTop = visibleRect.minY
        let visBot = visibleRect.maxY
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            let fr = fragment.layoutFragmentFrame
            if fr.maxY < visTop { return true }
            if fr.minY > visBot { return false }
            return true
        }
    }
    /// Computes the vertical bounds of the active caret (or IME marked text) in textView coordinates.
    func caretLineRectInTextView() -> CGRect? {
        guard let textLayoutManager,
              let tcs = textLayoutManager.textContentManager as? NSTextContentStorage else {
            return nil
        }
        let ns = string as NSString
        let fullLength = ns.length
        let insetY = textContainerInset.height
        let insetX = textContainerInset.width
        let defaultLineHeight = max(NoteMetrics.line, 19)

        if fullLength == 0 {
            return CGRect(x: insetX, y: insetY, width: 1, height: defaultLineHeight)
        }

        let targetRange: NSRange
        if hasMarkedText(), markedRange().location != NSNotFound {
            let marked = markedRange()
            let loc = min(max(0, marked.location), fullLength)
            let len = min(max(0, marked.length), fullLength - loc)
            targetRange = NSRange(location: loc, length: len)
        } else {
            let sel = selectedRange()
            let caretLoc = min(max(0, NSMaxRange(sel)), fullLength)
            targetRange = NSRange(location: caretLoc, length: 0)
        }

        // Trailing newline: TextKit 2 may place a zero-length end segment on the previous line;
        // inspect the extra-line fragment or advance past the last text line.
        if targetRange.length == 0,
           targetRange.location == fullLength,
           ns.character(at: fullLength - 1) == 0x0A,
           let trailingLoc = tcs.location(tcs.documentRange.location, offsetBy: fullLength - 1) {
            var resolved: CGRect?
            textLayoutManager.enumerateTextLayoutFragments(
                from: trailingLoc,
                options: [.ensuresLayout, .ensuresExtraLineFragment]
            ) { fragment in
                if let extraLine = fragment.textLineFragments.last, extraLine.characterRange.length == 0 {
                    let topY = fragment.layoutFragmentFrame.origin.y + extraLine.typographicBounds.minY + insetY
                    let h = max(extraLine.typographicBounds.height, defaultLineHeight)
                    resolved = CGRect(x: insetX, y: topY, width: 1, height: h)
                    return false
                }
                if let lastTextLine = fragment.textLineFragments.last(where: { $0.characterRange.length > 0 })
                    ?? fragment.textLineFragments.last {
                    let lineMaxY = fragment.layoutFragmentFrame.origin.y + lastTextLine.typographicBounds.maxY
                    let style = textStorage?.attribute(.paragraphStyle, at: fullLength - 1, effectiveRange: nil) as? NSParagraphStyle
                    let topY = lineMaxY + (style?.paragraphSpacing ?? 0) + (style?.lineSpacing ?? 0) + insetY
                    resolved = CGRect(x: insetX, y: topY, width: 1, height: defaultLineHeight)
                }
                return false
            }
            if let resolved {
                return resolved
            }
        }

        let queryRange: NSRange
        if targetRange.length > 0 {
            queryRange = targetRange
        } else if targetRange.location > 0 {
            queryRange = NSRange(location: targetRange.location - 1, length: 1)
        } else {
            queryRange = NSRange(location: 0, length: 0)
        }

        guard let start = tcs.location(tcs.documentRange.location, offsetBy: queryRange.location),
              let end = tcs.location(start, offsetBy: queryRange.length),
              let textRange = NSTextRange(location: start, end: end) else {
            return nil
        }

        textLayoutManager.ensureLayout(for: textRange)
        var unionRect = CGRect.null
        textLayoutManager.enumerateTextSegments(
            in: textRange,
            type: .standard,
            options: [.rangeNotRequired]
        ) { _, segmentRect, _, _ in
            unionRect = unionRect.isNull ? segmentRect : unionRect.union(segmentRect)
            return true
        }
        guard !unionRect.isNull else { return nil }
        let origin = textContainerOrigin
        return CGRect(
            x: unionRect.origin.x + origin.x,
            y: unionRect.origin.y + origin.y,
            width: max(unionRect.width, 1),
            height: max(unionRect.height, defaultLineHeight)
        )
    }

    /// Scrolls the enclosing scroll view only if needed so the active caret/marked line is fully visible
    /// with `bottomPadding` points of breathing room above the bottom edge.
    func ensureCaretVisible(bottomPadding: CGFloat, topPadding: CGFloat = 12) {
        guard let scrollView = enclosingScrollView else { return }
        guard let initialCaretRect = caretLineRectInTextView() else { return }
        if initialCaretRect.maxY + bottomPadding > scrollView.contentView.bounds.maxY
            || initialCaretRect.maxY + textContainerInset.height > baseContentHeight {
            (scrollView as? ClampedScrollView)?.refreshContentHeightIfNeeded()
        }
        recalcOverscroll(for: scrollView, debugTag: "ensureCaretVisible")
        guard let caretRect = caretLineRectInTextView() else { return }

        let clipView = scrollView.contentView
        let visibleBounds = clipView.bounds
        let visibleHeight = visibleBounds.height
        guard visibleHeight > 0 else { return }

        let minY = -scrollView.contentInsets.top
        let maxY = max(minY, scrollableContentHeight - visibleHeight)
        var targetY = visibleBounds.origin.y

        if caretRect.maxY + bottomPadding > visibleBounds.maxY {
            targetY = min(maxY, caretRect.maxY + bottomPadding - visibleHeight)
        } else if caretRect.minY - topPadding < visibleBounds.minY {
            targetY = max(minY, caretRect.minY - topPadding)
        }

        targetY = min(max(targetY, minY), maxY)
        guard abs(targetY - visibleBounds.origin.y) > 0.5 else { return }
        clipView.scroll(to: NSPoint(x: visibleBounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clipView)
    }
}

public extension NSTextView {
    /// Returns the laid-out TextKit 2 content height when this text view is backed by MarkdownEngine.
    func markdownMeasuredContentHeight(minimumHeight: CGFloat = 22) -> CGFloat? {
        (self as? NativeTextView)?.measuredBaseContentHeight(minimumHeight: minimumHeight)
    }

    /// Refreshes scrollable content geometry and bottom overscroll without mutating text storage or IME state.
    func markdownRefreshScrollableGeometry() {
        guard let native = self as? NativeTextView,
              let scrollView = native.enclosingScrollView else { return }
        native.recalcOverscroll(for: scrollView, debugTag: "markdownRefreshScrollableGeometry")
    }

    /// Ensures the active caret (or IME marked text) stays visible with bottom breathing room.
    func markdownEnsureCaretVisible(bottomPadding: CGFloat, topPadding: CGFloat = 12) {
        (self as? NativeTextView)?.ensureCaretVisible(bottomPadding: bottomPadding, topPadding: topPadding)
    }
}

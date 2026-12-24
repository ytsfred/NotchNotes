//
//  MarkdownTextLayoutFragment.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 12.04.26.
//
//  TextKit 2 replacement for CodeBlockLayoutManager.
//  Draws code-block backgrounds, LaTeX images, and task checkboxes
//  via NSTextLayoutFragment instead of NSLayoutManager glyph overrides.

import AppKit

// MARK: - Custom attribute keys for rendering overlays

extension NSAttributedString.Key {
    static let latexImage = NSAttributedString.Key("LatexRenderedImage")
    static let latexBounds = NSAttributedString.Key("LatexImageBounds")
    static let latexIsBlock = NSAttributedString.Key("LatexIsBlock")
    static let latexBlockOffsetY = NSAttributedString.Key("LatexBlockOffsetY")
    static let codeBlockEdge = NSAttributedString.Key("MarkdownCodeBlockEdge")
}

final class MarkdownTextLayoutFragment: NSTextLayoutFragment {

    // MARK: - FB15131180

    /// Maps to TextKit-2's private `extraLineFragmentAttributes` selector so we can pin the trailing extra-line metrics to body font; otherwise a trailing heading paragraph inflates `usageBoundsForTextContainer` by ~30pt when the caret enters it. Pattern from STTextView.
    @objc(extraLineFragmentAttributes)
    dynamic var stExtraLineFragmentAttributes: NSDictionary?

    // MARK: - Rendering surface

    /// Extend rendering bounds for code-block backgrounds (full container width)
    /// and block images drawn below text via paragraphSpacing.
    override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        if hasCodeBlockBackground || hasBlockquoteBar || hasHorizontalRuleLine {
            let containerWidth = textLayoutManager?.textContainer?.size.width ?? bounds.width
            // Extend left to container edge
            bounds.origin.x = -layoutFragmentFrame.origin.x
            bounds.size.width = containerWidth
        }
        // Extend bounds to cover block images that render below the text line
        // (visibleSource mode uses paragraphSpacing to create space for the image).
        for rect in blockImageRects(at: .zero) {
            bounds = bounds.union(rect)
        }
        return bounds
    }

    // MARK: - Drawing

    override func draw(at point: CGPoint, in context: CGContext) {
        // 1. Code-block backgrounds (behind text)
        drawCodeBlockBackground(at: point, in: context)

        // 2. Blockquote tinted card + left accent bar (behind text)
        drawBlockquoteBackgroundAndBar(at: point, in: context)

        // 3. Inline code rounded pill backgrounds (behind text)
        drawInlineCodePills(at: point, in: context)

        // 4. Full-width horizontal rule divider line
        drawHorizontalRule(at: point, in: context)

        // 5. LaTeX images (behind text — hidden markers are invisible anyway)
        drawLatexImages(at: point, in: context)

        // 6. Normal text
        super.draw(at: point, in: context)

        // 6b. Code-block border drawn AFTER super.draw so TextKit's per-glyph .backgroundColor
        // fill on the closing ``` fence never paints over the 1pt bottom border.
        drawCodeBlockBorder(at: point, in: context)

        // 7. Unordered list bullet dots (on top of hidden - / * markers)
        drawBulletDots(at: point, in: context)

        // 8. Task checkboxes (on top of hidden [ ]/[x] markers)
        drawTaskCheckboxes(at: point, in: context)
    }

    // MARK: - Helpers

    /// NSRange in the document for this fragment's content.
    private var fragmentNSRange: NSRange? {
        guard let tcs = textLayoutManager?.textContentManager as? NSTextContentStorage else { return nil }
        let start = tcs.offset(from: tcs.documentRange.location, to: rangeInElement.location)
        let end = tcs.offset(from: tcs.documentRange.location, to: rangeInElement.endLocation)
        guard start != NSNotFound, end != NSNotFound, end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private var textStorage: NSTextStorage? {
        (textLayoutManager?.textContentManager as? NSTextContentStorage)?.textStorage
    }

    /// Returns the drawing position for a character at `docIndex` (document-level NSRange location).
    /// `point` is the draw origin passed to `draw(at:in:)`.
    private func drawPosition(forDocumentCharAt docIndex: Int, point: CGPoint) -> (x: CGFloat, baselineY: CGFloat, lineHeight: CGFloat)? {
        guard let fragRange = fragmentNSRange else { return nil }
        let localIndex = docIndex - fragRange.location
        guard localIndex >= 0 else { return nil }

        // NSTextLineFragment.typographicBounds.origin.y is already relative to the
        // parent layout fragment, so we use it directly — accumulating per-line
        // heights would double-count the inter-line offset on wrapped lines.
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            if localIndex >= lr.location && localIndex < lr.location + lr.length {
                let charPos = lineFragment.locationForCharacter(at: localIndex)
                let tb = lineFragment.typographicBounds
                return (
                    x: point.x + tb.origin.x + charPos.x,
                    baselineY: point.y + tb.origin.y + charPos.y,
                    lineHeight: tb.height
                )
            }
        }
        return nil
    }

    /// Typographic bounds of the line fragment containing `localIndex`
    /// (index relative to the fragment, not the document).
    private func lineBounds(forLocalIndex localIndex: Int, point: CGPoint) -> CGRect? {
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            if localIndex >= lr.location && localIndex < lr.location + lr.length {
                let tb = lineFragment.typographicBounds
                return CGRect(x: point.x + lineFragment.glyphOrigin.x + tb.origin.x,
                              y: point.y + tb.origin.y,
                              width: tb.width,
                              height: tb.height)
            }
        }
        return nil
    }

    // MARK: - Code Block Background

    private var hasCodeBlockBackground: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        let bgColor = ts.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor
        guard let bgColor else { return false }
        return isCodeBlockBackgroundColor(bgColor)
    }

    private func drawCodeBlockBackground(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        // Only fenced code-block fragments get the full-width fill (first char must carry the code background).
        guard let color = ts.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor,
              isCodeBlockBackgroundColor(color) else { return }

        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width

        var effectiveHeight = layoutFragmentFrame.height
        if textLineFragments.count > 1,
           let lastLF = textLineFragments.last,
           lastLF.characterRange.length == 0 {
            effectiveHeight -= lastLF.typographicBounds.height
        }

        let scale = textLayoutManager?.textContainer?.textView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let rawY = point.y
        let rawMaxY = point.y + effectiveHeight
        let snappedY = (rawY * scale).rounded() / scale
        let snappedMaxY = (rawMaxY * scale).rounded() / scale

        let (isFirst, isLast) = codeBlockBoundaryFlags(for: range, in: ts)

        let bgRect = CGRect(
            x: point.x - layoutFragmentFrame.origin.x,
            y: snappedY,
            width: containerWidth,
            height: max(0, snappedMaxY - snappedY)
        )
        guard bgRect.width > 0, bgRect.height > 0 else { return }

        let cornerRadius = min(6.0, bgRect.width / 2, bgRect.height / 2)
        let topRadius: CGFloat = isFirst ? cornerRadius : 0
        let bottomRadius: CGFloat = isLast ? cornerRadius : 0

        // Draw full-width background, clipping out any active selection rects
        // so the system's blue selection highlight remains visible inside code blocks.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        let selectionRects = selectionRectsInDrawCoordinates(drawPoint: point, snappedY: snappedY, snappedMaxY: snappedMaxY)
        let fillPath = Self.codeBlockFillPath(in: bgRect, topRadius: topRadius, bottomRadius: bottomRadius)
        color.setFill()
        if selectionRects.isEmpty {
            context.addPath(fillPath)
            context.fillPath()
        } else {
            let combined = CGMutablePath()
            combined.addPath(fillPath)
            for r in selectionRects {
                let clipped = r.intersection(bgRect)
                if !clipped.isNull && !clipped.isEmpty {
                    combined.addRect(clipped)
                }
            }
            context.addPath(combined)
            context.fillPath(using: .evenOdd)
        }
    }

    private func drawCodeBlockBorder(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }
        guard let color = ts.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor,
              isCodeBlockBackgroundColor(color) else { return }

        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        var effectiveHeight = layoutFragmentFrame.height
        if textLineFragments.count > 1,
           let lastLF = textLineFragments.last,
           lastLF.characterRange.length == 0 {
            effectiveHeight -= lastLF.typographicBounds.height
        }
        let scale = textLayoutManager?.textContainer?.textView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let snappedY = (point.y * scale).rounded() / scale
        let snappedMaxY = ((point.y + effectiveHeight) * scale).rounded() / scale
        let (isFirst, isLast) = codeBlockBoundaryFlags(for: range, in: ts)
        let bgRect = CGRect(
            x: point.x - layoutFragmentFrame.origin.x,
            y: snappedY,
            width: containerWidth,
            height: max(0, snappedMaxY - snappedY)
        )
        guard bgRect.width > 0, bgRect.height > 0 else { return }

        let cornerRadius = min(6.0, bgRect.width / 2, bgRect.height / 2)
        let topRadius: CGFloat = isFirst ? cornerRadius : 0
        let bottomRadius: CGFloat = isLast ? cornerRadius : 0

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        let borderPath = Self.codeBlockBorderPath(
            in: bgRect,
            topRadius: topRadius,
            bottomRadius: bottomRadius,
            isFirst: isFirst,
            isLast: isLast
        )
        currentTheme.codeBlockBorder.setStroke()
        context.setLineWidth(1.0)
        context.addPath(borderPath)
        context.strokePath()
    }

    private func codeBlockBoundaryFlags(for range: NSRange, in ts: NSTextStorage) -> (isFirst: Bool, isLast: Bool) {
        if let edgeMask = ts.attribute(.codeBlockEdge, at: range.location, effectiveRange: nil) as? Int {
            return ((edgeMask & 1) != 0, (edgeMask & 2) != 0)
        }
        let hasPrev: Bool = {
            guard range.location > 0,
                  let prevColor = ts.attribute(.backgroundColor, at: range.location - 1, effectiveRange: nil) as? NSColor else {
                return false
            }
            return isCodeBlockBackgroundColor(prevColor)
        }()
        let hasNext: Bool = {
            let nextLoc = NSMaxRange(range)
            guard nextLoc < ts.length,
                  let nextColor = ts.attribute(.backgroundColor, at: nextLoc, effectiveRange: nil) as? NSColor else {
                return false
            }
            return isCodeBlockBackgroundColor(nextColor)
        }()
        return (!hasPrev, !hasNext)
    }

    private static func codeBlockFillPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + topRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRadius, y: rect.minY))
        if topRadius > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + topRadius),
                radius: topRadius
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        if bottomRadius > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY),
                radius: bottomRadius
            )
        }
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        if bottomRadius > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius),
                radius: bottomRadius
            )
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topRadius))
        if topRadius > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + topRadius, y: rect.minY),
                radius: topRadius
            )
        }
        path.closeSubpath()
        return path
    }

    private static func codeBlockBorderPath(
        in rect: CGRect,
        topRadius: CGFloat,
        bottomRadius: CGFloat,
        isFirst: Bool,
        isLast: Bool
    ) -> CGPath {
        let leftX = rect.minX + 0.5
        let rightX = rect.maxX - 0.5
        let topY = isFirst ? (rect.minY + 0.5) : rect.minY
        let bottomY = isLast ? (rect.maxY - 0.5) : rect.maxY
        let bTopR = isFirst ? max(0, topRadius - 0.5) : 0
        let bBotR = isLast ? max(0, bottomRadius - 0.5) : 0

        if isFirst && isLast {
            let insetRect = CGRect(x: leftX, y: topY, width: max(0, rightX - leftX), height: max(0, bottomY - topY))
            return codeBlockFillPath(in: insetRect, topRadius: bTopR, bottomRadius: bBotR)
        }

        let path = CGMutablePath()
        if isFirst {
            path.move(to: CGPoint(x: leftX, y: bottomY))
            path.addLine(to: CGPoint(x: leftX, y: topY + bTopR))
            if bTopR > 0 {
                path.addArc(
                    tangent1End: CGPoint(x: leftX, y: topY),
                    tangent2End: CGPoint(x: leftX + bTopR, y: topY),
                    radius: bTopR
                )
            }
            path.addLine(to: CGPoint(x: rightX - bTopR, y: topY))
            if bTopR > 0 {
                path.addArc(
                    tangent1End: CGPoint(x: rightX, y: topY),
                    tangent2End: CGPoint(x: rightX, y: topY + bTopR),
                    radius: bTopR
                )
            }
            path.addLine(to: CGPoint(x: rightX, y: bottomY))
        } else if isLast {
            path.move(to: CGPoint(x: leftX, y: topY))
            path.addLine(to: CGPoint(x: leftX, y: bottomY - bBotR))
            if bBotR > 0 {
                path.addArc(
                    tangent1End: CGPoint(x: leftX, y: bottomY),
                    tangent2End: CGPoint(x: leftX + bBotR, y: bottomY),
                    radius: bBotR
                )
            }
            path.addLine(to: CGPoint(x: rightX - bBotR, y: bottomY))
            if bBotR > 0 {
                path.addArc(
                    tangent1End: CGPoint(x: rightX, y: bottomY),
                    tangent2End: CGPoint(x: rightX, y: bottomY - bBotR),
                    radius: bBotR
                )
            }
            path.addLine(to: CGPoint(x: rightX, y: topY))
        } else {
            path.move(to: CGPoint(x: leftX, y: topY))
            path.addLine(to: CGPoint(x: leftX, y: bottomY))
            path.move(to: CGPoint(x: rightX, y: topY))
            path.addLine(to: CGPoint(x: rightX, y: bottomY))
        }
        return path
    }

    private var currentTheme: MarkdownEditorTheme {
        (textLayoutManager?.textContainer?.textView as? NativeTextView)?.configuration.theme ?? .default
    }

    private var hasBlockquoteBar: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        return (ts.attribute(.blockquoteBar, at: range.location, effectiveRange: nil) as? Bool) == true
    }

    private var hasHorizontalRuleLine: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        return (ts.attribute(.horizontalRuleLine, at: range.location, effectiveRange: nil) as? Bool) == true
    }

    private func drawBlockquoteBackgroundAndBar(at point: CGPoint, in context: CGContext) {
        guard hasBlockquoteBar else { return }
        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        var effectiveHeight = layoutFragmentFrame.height
        if textLineFragments.count > 1,
           let lastLF = textLineFragments.last,
           lastLF.characterRange.length == 0 {
            effectiveHeight -= lastLF.typographicBounds.height
        }
        guard effectiveHeight > 2 else { return }

        let theme = currentTheme
        let originX = point.x - layoutFragmentFrame.origin.x
        let cardRect = CGRect(x: originX, y: point.y + 1, width: containerWidth, height: max(4, effectiveHeight - 4))
        let barRect = CGRect(x: originX, y: cardRect.minY, width: 2.5, height: cardRect.height)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        theme.blockquoteBackground.setFill()
        NSBezierPath(roundedRect: cardRect, xRadius: 5, yRadius: 5).fill()

        theme.blockquoteAccent.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
    }

    private func drawInlineCodePills(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let fragRange = fragmentNSRange, fragRange.length > 0 else { return }
        let theme = currentTheme
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        ts.enumerateAttribute(.inlineCodePill, in: fragRange, options: []) { value, attrRange, _ in
            guard (value as? Bool) == true, attrRange.length > 0 else { return }
            let localStart = attrRange.location - fragRange.location
            let localEnd = localStart + attrRange.length
            for lf in textLineFragments {
                let lr = lf.characterRange
                let segStart = max(localStart, lr.location)
                let segEnd = min(localEnd, lr.location + lr.length)
                guard segEnd > segStart else { continue }
                let x0 = lf.locationForCharacter(at: segStart).x
                let x1: CGFloat = segEnd < lr.location + lr.length
                    ? lf.locationForCharacter(at: segEnd).x
                    : lf.typographicBounds.maxX
                let tb = lf.typographicBounds
                let pillRect = CGRect(
                    x: point.x + tb.origin.x + x0 - 3,
                    y: point.y + tb.origin.y + 1,
                    width: max(4, (x1 - x0) + 6),
                    height: max(4, tb.height - 2)
                )
                theme.inlineCodeBackground.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4).fill()
            }
        }
    }

    private func drawHorizontalRule(at point: CGPoint, in context: CGContext) {
        guard hasHorizontalRuleLine else { return }
        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        let originX = point.x - layoutFragmentFrame.origin.x
        let midY = point.y + layoutFragmentFrame.height * 0.45
        let lineRect = CGRect(x: originX, y: floor(midY), width: containerWidth, height: 1)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        currentTheme.horizontalRuleColor.setFill()
        NSBezierPath(rect: lineRect).fill()
    }

    private func drawBulletDots(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let fragRange = fragmentNSRange, fragRange.length > 0 else { return }
        let theme = currentTheme
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        ts.enumerateAttribute(.bulletDot, in: fragRange, options: []) { [weak self] value, attrRange, _ in
            guard let self, (value as? Bool) == true else { return }
            guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }
            let dotSize = NoteMetrics.dot
            let dotX = pos.x + (NoteMetrics.circle - dotSize) / 2
            let centerY = pos.baselineY - NSFont.systemFont(ofSize: NoteMetrics.body).capHeight / 2
            let dotRect = CGRect(x: dotX, y: centerY - dotSize / 2, width: dotSize, height: dotSize)
            theme.mutedText.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }
    }

    /// Returns active text-selection rectangles intersecting this fragment, in
    /// the same draw-relative coordinate system used by `drawCodeBlockBackground`.
    private func selectionRectsInDrawCoordinates(drawPoint: CGPoint, snappedY: CGFloat, snappedMaxY: CGFloat) -> [CGRect] {
        guard let tlm = textLayoutManager else { return [] }
        var rects: [CGRect] = []

        let dx = drawPoint.x - layoutFragmentFrame.origin.x
        let myRange = self.rangeInElement

        for selection in tlm.textSelections {
            for textRange in selection.textRanges {
                let interStart = textRange.location.compare(myRange.location) == .orderedAscending
                    ? myRange.location : textRange.location
                let interEnd = textRange.endLocation.compare(myRange.endLocation) == .orderedDescending
                    ? myRange.endLocation : textRange.endLocation
                guard interStart.compare(interEnd) == .orderedAscending,
                      let intersection = NSTextRange(location: interStart, end: interEnd) else { continue }

                tlm.enumerateTextSegments(in: intersection, type: .selection, options: []) { _, segFrame, _, _ in
                    // Expand vertically to match the bgRect's snapped span so the
                    // even-odd cut-out is geometrically congruent with the fill.
                    let drawRect = CGRect(
                        x: segFrame.origin.x + dx,
                        y: snappedY,
                        width: segFrame.width,
                        height: snappedMaxY - snappedY
                    )
                    rects.append(drawRect)
                    return true
                }
            }
        }
        return rects
    }

    private func isCodeBlockBackgroundColor(_ color: NSColor) -> Bool {
        let highlighter = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.services.syntaxHighlighter
            ?? PlainTextSyntaxHighlighter()
        let currentBg = highlighter.backgroundColor()
        guard let colorRGB = color.usingColorSpace(.deviceRGB),
              let currentBgRGB = currentBg.usingColorSpace(.deviceRGB) else { return false }
        let tolerance: CGFloat = 0.03
        return abs(colorRGB.redComponent - currentBgRGB.redComponent) < tolerance &&
               abs(colorRGB.greenComponent - currentBgRGB.greenComponent) < tolerance &&
               abs(colorRGB.blueComponent - currentBgRGB.blueComponent) < tolerance
    }

    // MARK: - LaTeX / Block Image Helpers

    /// Compute the draw rect for a block image at `attrRange` using `point` as
    /// the draw origin.  Shared by `drawLatexImages` and `blockImageRects` so
    /// bounds and rendering stay in sync.
    private func blockImageDrawRect(
        attrRange: NSRange,
        imageBounds: CGRect,
        blockOffsetY: CGFloat?,
        point: CGPoint
    ) -> CGRect? {
        guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return nil }
        let localIndex = attrRange.location - (fragmentNSRange?.location ?? 0)
        let lb = lineBounds(forLocalIndex: localIndex, point: point)
        let lineHeight = lb?.height ?? pos.lineHeight
        let lineMinY = lb?.origin.y ?? (pos.baselineY - lineHeight)

        let yPosition: CGFloat
        if let blockOffsetY {
            yPosition = lineMinY + blockOffsetY
        } else {
            yPosition = lineMinY + (lineHeight - imageBounds.height) / 2
        }
        return CGRect(x: pos.x, y: yPosition,
                       width: imageBounds.width, height: imageBounds.height)
    }

    /// Returns the rects of all block images in this fragment, relative to
    /// `point`.  Used by `renderingSurfaceBounds` (with `.zero`) to extend
    /// the surface so images drawn in paragraphSpacing aren't clipped.
    private func blockImageRects(at point: CGPoint) -> [CGRect] {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var rects: [CGRect] = []
        ts.enumerateAttribute(.latexImage, in: range, options: []) { value, attrRange, _ in
            guard value is NSImage else { return }
            let isBlock = ts.attribute(.latexIsBlock, at: attrRange.location, effectiveRange: nil) as? Bool ?? false
            guard isBlock else { return }
            let boundsVal = ts.attribute(.latexBounds, at: attrRange.location, effectiveRange: nil) as? NSValue
            let imageBounds = boundsVal?.rectValue ?? .zero
            let blockOffsetY = ts.attribute(.latexBlockOffsetY, at: attrRange.location, effectiveRange: nil) as? CGFloat
            if let rect = blockImageDrawRect(attrRange: attrRange, imageBounds: imageBounds, blockOffsetY: blockOffsetY, point: point) {
                rects.append(rect)
            }
        }
        return rects
    }

    // MARK: - LaTeX Images

    private func drawLatexImages(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        ts.enumerateAttribute(.latexImage, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, let image = value as? NSImage else { return }

            let boundsVal = ts.attribute(.latexBounds, at: attrRange.location, effectiveRange: nil) as? NSValue
            let imageBounds = boundsVal?.rectValue ?? CGRect(origin: .zero, size: image.size)
            let isBlock = ts.attribute(.latexIsBlock, at: attrRange.location, effectiveRange: nil) as? Bool ?? false
            let blockOffsetY = ts.attribute(.latexBlockOffsetY, at: attrRange.location, effectiveRange: nil) as? CGFloat

            guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }

            let drawRect: CGRect
            if isBlock {
                guard let rect = blockImageDrawRect(attrRange: attrRange, imageBounds: imageBounds, blockOffsetY: blockOffsetY, point: point) else { return }
                drawRect = rect
            } else {
                let descent = imageBounds.origin.y
                drawRect = CGRect(x: pos.x,
                                  y: pos.baselineY + descent - imageBounds.height,
                                  width: imageBounds.width, height: imageBounds.height)
            }
            image.draw(in: drawRect)
        }
    }

    // MARK: - Task List Checkboxes

    private func drawTaskCheckboxes(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }
        let selectionRanges: [NSRange] = {
            guard let tv = textLayoutManager?.textContainer?.textView else { return [] }
            return tv.selectedRanges.map { $0.rangeValue }.filter { $0.length > 0 }
        }()

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        ts.enumerateAttribute(.taskCheckbox, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, value != nil else { return }
            if selectionRanges.contains(where: { NSIntersectionRange($0, attrRange).length > 0 }) { return }

            let isChecked = (value as? Bool) ?? false
            guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }

            guard let style = ts.attribute(.paragraphStyle, at: attrRange.location, effectiveRange: nil) as? NSParagraphStyle else { return }
            let size = NoteMetrics.circle
            let boxX = point.x + style.headIndent - NoteMetrics.column
            let centerY = pos.baselineY - NSFont.systemFont(ofSize: NoteMetrics.body).capHeight / 2
            let boxY = centerY - size / 2

            let scale = textLayoutManager?.textContainer?.textView?.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor ?? 2.0
            func alignToPixel(_ value: CGFloat) -> CGFloat {
                (value * scale).rounded(.toNearestOrAwayFromZero) / scale
            }
            let boxRect = CGRect(x: alignToPixel(boxX), y: alignToPixel(boxY), width: size, height: size)
            guard !boxRect.isEmpty, !boxRect.isNull else { return }

            let theme = currentTheme
            let checkboxRadius = theme.isCircularCheckbox ? (size / 2) : max(3, size * 0.28)
            let checkboxPath = NSBezierPath(
                roundedRect: isChecked ? boxRect : boxRect.insetBy(dx: NoteMetrics.stroke / 2, dy: NoteMetrics.stroke / 2),
                xRadius: checkboxRadius,
                yRadius: checkboxRadius
            )

            if isChecked {
                theme.checkboxFill.setFill()
                checkboxPath.fill()

                let checkPath = NSBezierPath()
                checkPath.lineWidth = NoteMetrics.tick
                checkPath.lineCapStyle = .round
                checkPath.lineJoinStyle = .round
                checkPath.move(to: CGPoint(x: boxRect.minX + size * 0.26, y: boxRect.midY + size * 0.02))
                checkPath.line(to: CGPoint(x: boxRect.minX + size * 0.43, y: boxRect.maxY - size * 0.27))
                checkPath.line(to: CGPoint(x: boxRect.maxX - size * 0.22, y: boxRect.minY + size * 0.30))
                theme.checkboxCheckmark.setStroke()
                checkPath.stroke()
            } else {
                NSColor(white: 1.0, alpha: 0.035).setFill()
                checkboxPath.fill()
                theme.checkboxBorder.setStroke()
                checkboxPath.lineWidth = NoteMetrics.stroke
                checkboxPath.stroke()
            }
        }
    }
}

// MARK: - Layout Manager Delegate

final class MarkdownLayoutManagerDelegate: NSObject, NSTextLayoutManagerDelegate {
    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        renderingAttributesForLink link: Any,
        at location: any NSTextLocation,
        defaultAttributes renderingAttributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any]? {
        guard let color = (textLayoutManager.textContainer?.textView as? NativeTextView)?
            .configuration.theme.urlLinkColor else { return renderingAttributes }
        var attributes = renderingAttributes
        attributes[.foregroundColor] = color
        return attributes
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = MarkdownTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        // Seed body font + paragraphStyle so the trailing fragment doesn't inherit heading metrics (FB15131180).
        if let textView = textLayoutManager.textContainer?.textView as? NativeTextView {
            let baseFont = textView.baseFont
            let para = NSMutableParagraphStyle()
            let lineHeight = layoutBridgeDefaultLineHeight(for: baseFont, using: textView.layoutBridge)
            para.minimumLineHeight = NoteMetrics.blank
            para.maximumLineHeight = NoteMetrics.blank
            para.lineSpacing = 0
            para.paragraphSpacing = ceil(lineHeight * textView.configuration.paragraph.spacingFactor)
            para.paragraphSpacingBefore = NoteMetrics.lineSpacing
            fragment.stExtraLineFragmentAttributes = NSDictionary(dictionary: [
                NSAttributedString.Key.font: baseFont,
                NSAttributedString.Key.foregroundColor: textView.configuration.theme.bodyText,
                NSAttributedString.Key.paragraphStyle: para
            ])
        }
        return fragment
    }
}

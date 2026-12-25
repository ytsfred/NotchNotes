//
//  MarkdownStyler+TextStyling.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Heading, emphasis (bold / italic / bold+italic) and strikethrough attribute generation.
//

import AppKit
import Foundation

extension MarkdownStyler {

    // MARK: Headings

    static func isSystemFontName(_ fontName: String) -> Bool {
        fontName.isEmpty
            || fontName.hasPrefix(".")
            || fontName == "SF Pro"
            || fontName == NSFont.systemFont(ofSize: NoteMetrics.body).fontName
    }

    static func resolvedHeadingFont(fontName: String, size: CGFloat) -> NSFont {
        if !isSystemFontName(fontName), let base = NSFont(name: fontName, size: size) {
            let bold = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
            if bold.fontDescriptor.symbolicTraits.contains(.bold) {
                return bold
            }
            let desc = base.fontDescriptor.withSymbolicTraits(.bold)
            if let descriptorBold = NSFont(descriptor: desc, size: size) {
                return descriptorBold
            }
            return base
        }
        return NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    static func styleHeadings(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        for token in ctx.tokens where token.kind == .heading {
            let paraRange = ctx.nsText.paragraphRange(for: token.range)
            guard intersectsScope(paraRange, scopedRanges: ctx.scopedRanges) else { continue }
            let level = token.markerRanges.first?.length ?? 1
            let multiplier = ctx.configuration.headings.fontMultiplier(for: level)
            let fontSize = ctx.baseFont.pointSize * multiplier
            let headingFont = resolvedHeadingFont(fontName: ctx.fontName, size: fontSize)
            let naturalLineHeight = ceil(layoutBridgeDefaultLineHeight(for: headingFont, using: ctx.layoutBridge))
            let baseLine = max(NoteMetrics.line, ctx.baseDefaultLineHeight)
            let headingLineHeight = max(baseLine, naturalLineHeight + (fontSize > ctx.baseFont.pointSize ? 2 : 0))
            let headingPara = NSMutableParagraphStyle()
            headingPara.minimumLineHeight = headingLineHeight
            headingPara.maximumLineHeight = headingLineHeight
            headingPara.lineSpacing = NoteMetrics.lineSpacing
            let beforeEm = ctx.configuration.headings.topSpacingEm(for: level)
            headingPara.paragraphSpacingBefore = headingFont.pointSize * beforeEm
            headingPara.paragraphSpacing = max(ctx.baseParagraphSpacing, NoteMetrics.paragraphSpacing)
            attrs.append((paraRange, [.paragraphStyle: headingPara]))

            if ctx.caretLocation == NSNotFound, token.contentRange.location > token.range.location {
                let prefix = NSRange(location: token.range.location, length: token.contentRange.location - token.range.location)
                attrs.append((prefix, [.font: ctx.inlineMarkerFont, .foregroundColor: NSColor.clear]))
            } else {
                for markerRange in token.markerRanges {
                    attrs.append((markerRange, [
                        .font: headingFont,
                        .foregroundColor: ctx.configuration.theme.headingMarker
                    ]))
                }
            }
            attrs.append((token.contentRange, [.font: headingFont]))
        }
        return attrs
    }

    // MARK: Bold / Italic / Bold+Italic

    static func styleEmphasis(_ ctx: StylingContext) -> [StyledRange] {
        // Per-char trait map collapsed into contiguous font runs so nested emphasis combines instead of overwriting.
        // When scopedRanges is supplied, allocate only the bounding slice instead of the whole document.
        let len = ctx.nsText.length
        guard len > 0 else { return [] }

        let sliceStart: Int
        let sliceEnd: Int
        if let scoped = ctx.scopedRanges, !scoped.isEmpty {
            var lo = Int.max
            var hi = 0
            for range in scoped {
                let clipped = NSIntersectionRange(range, ctx.fullRange)
                guard clipped.length > 0 else { continue }
                lo = min(lo, clipped.location)
                hi = max(hi, NSMaxRange(clipped))
            }
            guard lo < hi else { return [] }
            sliceStart = lo
            sliceEnd = hi
        } else {
            sliceStart = 0
            sliceEnd = len
        }

        let sliceLen = sliceEnd - sliceStart
        var traits = [UInt8](repeating: 0, count: sliceLen)
        let boldBit: UInt8 = 1
        let italicBit: UInt8 = 2
        var anyMarked = false

        for token in ctx.tokens {
            let mask: UInt8
            switch token.kind {
            case .bold: mask = boldBit
            case .italic: mask = italicBit
            case .boldItalic: mask = boldBit | italicBit
            default: continue
            }
            let r = token.contentRange
            guard intersectsScope(r, scopedRanges: ctx.scopedRanges) else { continue }
            if MarkdownDetection.isInsideCodeBlock(range: token.range, codeTokens: ctx.codeTokens) { continue }
            let lower = max(r.location, sliceStart)
            let upper = min(r.location + r.length, sliceEnd)
            guard lower < upper else { continue }
            anyMarked = true
            for i in lower..<upper {
                traits[i - sliceStart] |= mask
            }
        }
        guard anyMarked else { return [] }

        let regularItalic = emphasisAttributes(baseFont: ctx.baseFont, bold: false, italic: true)
        let regularBold = emphasisAttributes(baseFont: ctx.baseFont, bold: true, italic: false)
        let regularBoldItalic = emphasisAttributes(baseFont: ctx.baseFont, bold: true, italic: true)

        var attrs: [StyledRange] = []
        var offset = 0
        while offset < sliceLen {
            let t = traits[offset]
            if t == 0 { offset += 1; continue }
            var endOffset = offset + 1
            while endOffset < sliceLen && traits[endOffset] == t { endOffset += 1 }
            let absStart = sliceStart + offset
            let range = NSRange(location: absStart, length: endOffset - offset)
            let styled: [NSAttributedString.Key: Any]
            if t == boldBit | italicBit {
                styled = headingAwareEmphasis(in: ctx, contentLocation: absStart, bold: true, italic: true) ?? regularBoldItalic
            } else if t == boldBit {
                styled = headingAwareEmphasis(in: ctx, contentLocation: absStart, bold: true, italic: false) ?? regularBold
            } else {
                styled = headingAwareEmphasis(in: ctx, contentLocation: absStart, bold: false, italic: true) ?? regularItalic
            }
            attrs.append((range, styled))
            offset = endOffset
        }
        return attrs
    }

    // MARK: Strikethrough

    static func styleStrikethrough(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        for token in ctx.tokens where token.kind == .strikethrough {
            guard intersectsScope(token.range, scopedRanges: ctx.scopedRanges) else { continue }
            let mutedText = ctx.configuration.theme.mutedText
            attrs.append((token.contentRange, [
                .foregroundColor: mutedText,
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: mutedText
            ]))
            appendSecondaryMarkers(for: token, to: &attrs, theme: ctx.configuration.theme)
        }
        return attrs
    }

    // MARK: Highlight ==text==

    static func styleHighlights(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        for token in ctx.tokens where token.kind == .highlight {
            guard intersectsScope(token.range, scopedRanges: ctx.scopedRanges) else { continue }
            attrs.append((token.contentRange, [
                .foregroundColor: ctx.configuration.theme.highlightText,
                .backgroundColor: ctx.configuration.theme.highlightBackground
            ]))
            appendSecondaryMarkers(for: token, to: &attrs, theme: ctx.configuration.theme)
        }
        return attrs
    }

    private static let synthesizedItalicShear: CGFloat = 0.24

    private static func slantedFont(from font: NSFont) -> NSFont {
        let s = font.pointSize
        let transform = AffineTransform(
            m11: s,
            m12: 0,
            m21: s * synthesizedItalicShear,
            m22: s,
            tX: 0,
            tY: 0
        )
        return NSFont(descriptor: font.fontDescriptor, textTransform: transform) ?? font
    }

    private static func emphasisAttributes(
        baseFont: NSFont,
        bold: Bool,
        italic: Bool
    ) -> [NSAttributedString.Key: Any] {
        var font = baseFont
        if bold {
            let converted = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            if converted.fontDescriptor.symbolicTraits.contains(.bold) {
                font = converted
            } else if let descFont = NSFont(
                descriptor: font.fontDescriptor.withSymbolicTraits(.bold),
                size: font.pointSize
            ) {
                font = descFont
            }
        }

        if italic {
            let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            if converted.fontDescriptor.symbolicTraits.contains(.italic) {
                font = converted
            } else if let descFont = NSFont(
                descriptor: font.fontDescriptor.withSymbolicTraits(bold ? [.bold, .italic] : .italic),
                size: font.pointSize
            ), descFont.fontDescriptor.symbolicTraits.contains(.italic) {
                font = descFont
            } else {
                // Fonts without a native italic face (e.g. Hannotate SC) use an affine shear font matrix,
                // which TextKit 2 renders as true slanted glyphs (unlike .obliqueness which TextKit 2 ignores).
                font = slantedFont(from: font)
            }
        }

        return [.font: font]
    }

    /// Returns heading-sized emphasis attributes when the location sits inside a heading, else `nil` so emphasis doesn't shrink mid-line.
    private static func headingAwareEmphasis(
        in ctx: StylingContext,
        contentLocation: Int,
        bold: Bool,
        italic: Bool
    ) -> [NSAttributedString.Key: Any]? {
        guard let headingToken = ctx.tokens.first(where: {
            $0.kind == .heading && NSLocationInRange(contentLocation, $0.contentRange)
        }) else { return nil }
        let level = headingToken.markerRanges.first?.length ?? 1
        let multiplier = ctx.configuration.headings.fontMultiplier(for: level)
        let headingSize = ctx.baseFont.pointSize * multiplier
        let headingBase = resolvedHeadingFont(fontName: ctx.fontName, size: headingSize)
        return emphasisAttributes(baseFont: headingBase, bold: bold, italic: italic)
    }
}

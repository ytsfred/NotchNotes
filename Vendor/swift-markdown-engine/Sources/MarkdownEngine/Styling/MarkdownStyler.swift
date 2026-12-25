//
//  MarkdownStyler.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// Applies the Markdown look (bold, links, code, headings, etc.) based on
// the current text and cursor position.
//
// Token-class–specific styling lives in extension files:
//   - MarkdownStyler+TextStyling.swift   (headings, emphasis, strikethrough)
//   - MarkdownStyler+Links.swift         (auto / markdown / wiki links)
//   - MarkdownStyler+Code.swift          (fenced + inline code)
//   - MarkdownStyler+Latex.swift         (block + inline LaTeX)
//   - MarkdownStyler+Images.swift        (image embeds)
//   - MarkdownStyler+TaskCheckboxes.swift
import AppKit
import Foundation

// MARK: - Regexes used only by styling

extension MarkdownStyler {
    static let linkDataDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )
    static let incompleteLinkRegexes: [NSRegularExpression] = [
        "\\[\\]",
        "\\[\\[\\]\\]",
        "\\[[^\\]\\r\\n]*$",
        "\\[[^\\]\\r\\n]+\\](?!\\()",
        "\\[[^\\]\\r\\n]+\\]\\([^)\\r\\n]*$",
        "\\[[^\\]\\r\\n]+\\]\\(\\)"
    ].map { try! NSRegularExpression(pattern: $0) }
    static let taskListRegex: NSRegularExpression = try! NSRegularExpression(
        pattern: #"^([ \t]*)([-*•]|(?:\d+|a)\.)([ \t]+)(\[[ xX]\])(?=[ \t])"#,
        options: [.anchorsMatchLines]
    )
    static let blockquoteRegex: NSRegularExpression = try! NSRegularExpression(
        pattern: #"^([ \t]*)(>)([ \t]?)(.*)$"#,
        options: [.anchorsMatchLines]
    )
    static let horizontalRuleStyleRegex: NSRegularExpression = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:-{3,}|\*{3,}|_{3,})[ \t]*$"#,
        options: [.anchorsMatchLines]
    )
}

// MARK: - Styling Context

extension MarkdownStyler {
    struct StylingContext {
        let text: String
        let nsText: NSString
        let fullRange: NSRange
        // When non-nil, scan-based sub-methods only scan these ranges.
        let scopedRanges: [NSRange]?
        let tokens: [MarkdownToken]
        let codeTokens: [MarkdownToken]
        let activeTokenIndices: Set<Int>
        let baseFont: NSFont
        let baseDescriptor: NSFontDescriptor
        let fontName: String
        let caretLocation: Int
        let layoutBridge: LayoutBridge?
        let baseDefaultLineHeight: CGFloat
        let baseParagraphSpacing: CGFloat
        let codeFont: NSFont
        let codeBackgroundColor: NSColor
        let codeParagraphStyle: NSParagraphStyle
        let hiddenMarkerFont: NSFont
        let inlineMarkerFont: NSFont
        let latexMarkerFont: NSFont
        let configuration: MarkdownEditorConfiguration

        var services: MarkdownEditorServices { configuration.services }
    }
}

typealias StyledRange = (range: NSRange, attributes: [NSAttributedString.Key: Any])

// MARK: - Public API

enum MarkdownStyler {

    static func styleAttributes(
        text: String,
        fontName: String,
        fontSize: CGFloat,
        layoutBridge: LayoutBridge? = nil,
        caretLocation: Int,
        activeTokenIndices: Set<Int>,
        wikiLinkIDProvider: (NSRange) -> String? = { _ in nil },
        precomputedTokens: [MarkdownToken]? = nil,
        scopedRanges: [NSRange]? = nil,
        configuration: MarkdownEditorConfiguration = .default
    ) -> [StyledRange] {
        let tokens = precomputedTokens ?? MarkdownTokenizer.parseTokens(in: text)
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let codeTokens = tokens.filter { $0.kind == .codeBlock || $0.kind == .inlineCode }
        let baseFont = NSFont(name: fontName, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
        let baseDefaultLineHeight = ceil(
            layoutBridge?.defaultLineHeight(for: baseFont)
            ?? (baseFont.ascender - baseFont.descender + baseFont.leading)
        )
        let baseParagraphSpacing = ceil(baseDefaultLineHeight * configuration.paragraph.spacingFactor)

        let codeFontSize = round(fontSize * configuration.codeBlock.fontSizeScale)
        let codeFont = configuration.services.syntaxHighlighter.codeFont(size: codeFontSize)
        let codeBackgroundColor = configuration.services.syntaxHighlighter.backgroundColor()
        let codeLineHeight: CGFloat = layoutBridge?.defaultLineHeight(for: codeFont)
            ?? (codeFont.ascender - codeFont.descender + codeFont.leading)
        let codeParagraphStyle: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            style.lineSpacing = 0
            let codeBlockSpacing = configuration.codeBlock.paragraphSpacing
            let codeBlockIndent = configuration.codeBlock.horizontalIndent
            style.paragraphSpacingBefore = codeBlockSpacing
            style.paragraphSpacing = codeBlockSpacing
            style.headIndent = codeBlockIndent
            style.firstLineHeadIndent = codeBlockIndent
            style.tailIndent = -codeBlockIndent
            style.minimumLineHeight = ceil(codeLineHeight)
            style.maximumLineHeight = ceil(codeLineHeight)
            return style
        }()

        let hiddenMarkerSize = configuration.markers.hiddenMarkerFontSize
        let ctx = StylingContext(
            text: text,
            nsText: nsText,
            fullRange: fullRange,
            scopedRanges: scopedRanges,
            tokens: tokens,
            codeTokens: codeTokens,
            activeTokenIndices: activeTokenIndices,
            baseFont: baseFont,
            baseDescriptor: baseFont.fontDescriptor,
            fontName: fontName,
            caretLocation: caretLocation,
            layoutBridge: layoutBridge,
            baseDefaultLineHeight: baseDefaultLineHeight,
            baseParagraphSpacing: baseParagraphSpacing,
            codeFont: codeFont,
            codeBackgroundColor: codeBackgroundColor,
            codeParagraphStyle: codeParagraphStyle,
            hiddenMarkerFont: codeFont,
            inlineMarkerFont: NSFont.systemFont(ofSize: hiddenMarkerSize),
            latexMarkerFont: NSFont(name: fontName, size: hiddenMarkerSize)
                ?? NSFont.systemFont(ofSize: hiddenMarkerSize),
            configuration: configuration
        )

        var result: [StyledRange] = []
        let listsEnabled = configuration.lists.helpersEnabled
        result += MarkdownLists.paragraphAttributes(
            for: text,
            baseFont: baseFont,
            nsText: nsText,
            fullRange: fullRange,
            scopedRanges: scopedRanges,
            listsEnabled: listsEnabled,
            defaultLineHeight: baseDefaultLineHeight,
            defaultParagraphSpacing: baseParagraphSpacing,
            configuration: configuration
        )
        result += styleBlockquotes(ctx)
        result += styleHeadings(ctx)
        result += styleEmphasis(ctx)
        result += styleStrikethrough(ctx)
        result += styleHighlights(ctx)
        result += styleAutoLinks(ctx)
        result += styleWikiLinks(ctx, wikiLinkIDProvider: wikiLinkIDProvider)
        result += styleImageEmbeds(ctx)
        result += styleMarkdownLinks(ctx)
        result += styleCodeBlocks(ctx)
        result += styleInlineCode(ctx)
        result += styleBlockLatex(ctx)
        result += styleInlineLatex(ctx)
        result += styleHorizontalRules(ctx)
        result += styleIncompleteLinkBrackets(ctx)
        result += styleTaskCheckboxes(ctx)
        result += styleBulletMarkers(ctx)
        result += shrinkInactiveMarkers(ctx)
        return result
    }
}

// MARK: - Shared helpers used by multiple styling extensions

extension MarkdownStyler {

    static func intersectsScope(_ range: NSRange, scopedRanges: [NSRange]?) -> Bool {
        guard let scopedRanges, !scopedRanges.isEmpty else { return true }
        guard range.location != NSNotFound, range.length > 0 else { return false }
        for scope in scopedRanges where scope.location != NSNotFound && scope.length > 0 {
            if NSIntersectionRange(range, scope).length > 0 {
                return true
            }
        }
        return false
    }

    static func appendSecondaryMarkers(
        for token: MarkdownToken,
        to attrs: inout [StyledRange],
        theme: MarkdownEditorTheme
    ) {
        token.markerRanges.forEach {
            attrs.append(($0, [.foregroundColor: theme.mutedText]))
        }
    }

    enum RenderedStandaloneBlockMode {
        case collapsedSource(markerTexts: [String])
        case visibleSource(imageGap: CGFloat)
    }

    static func appendRenderedStandaloneBlock(
        for token: MarkdownToken,
        rawContent: String,
        image: NSImage,
        imageBounds: CGRect,
        paragraphSpacingBefore: CGFloat,
        paragraphSpacing: CGFloat,
        alignment: NSTextAlignment,
        mode: RenderedStandaloneBlockMode,
        ctx: StylingContext,
        attrs: inout [StyledRange]
    ) -> Bool {
        guard let paraRange = token.standaloneParagraphRange(in: ctx.nsText) else { return false }

        let para = NSMutableParagraphStyle()
        let baseLineHeight = layoutBridgeDefaultLineHeight(for: ctx.baseFont, using: ctx.layoutBridge)
        para.paragraphSpacingBefore = max(para.paragraphSpacingBefore, paragraphSpacingBefore)
        para.alignment = alignment

        switch mode {
        case .collapsedSource(let markerTexts):
            let neededHeight = max(para.minimumLineHeight, imageBounds.height, baseLineHeight)
            para.minimumLineHeight = neededHeight
            para.maximumLineHeight = max(para.maximumLineHeight, neededHeight)
            para.paragraphSpacing = max(para.paragraphSpacing, paragraphSpacing)
            para.lineBreakMode = .byClipping

            let collapsedPara = NSMutableParagraphStyle()
            collapsedPara.maximumLineHeight = 1
            collapsedPara.paragraphSpacing = 0
            collapsedPara.paragraphSpacingBefore = 0

            let leadingWhitespaceUnits = rawContent.utf16.prefix { codeUnit in
                guard let scalar = UnicodeScalar(UInt32(codeUnit)) else { return false }
                return CharacterSet.whitespacesAndNewlines.contains(scalar)
            }.count
            let contentEnd = NSMaxRange(token.contentRange)
            let anchorLocation = min(token.contentRange.location + leadingWhitespaceUnits, contentEnd - 1)

            var paragraphAttributes: [StyledRange] = []
            ctx.nsText.enumerateSubstrings(in: paraRange, options: .byParagraphs) { _, _, enclosingRange, _ in
                if NSLocationInRange(anchorLocation, enclosingRange) {
                    paragraphAttributes.append((enclosingRange, [.paragraphStyle: para]))
                } else {
                    paragraphAttributes.append((enclosingRange, [.paragraphStyle: collapsedPara]))
                }
            }
            attrs.append(contentsOf: paragraphAttributes)

            if leadingWhitespaceUnits > 0 {
                let leadingRange = NSRange(location: token.contentRange.location, length: leadingWhitespaceUnits)
                let leadingText = ctx.nsText.substring(with: leadingRange)
                attrs.append((leadingRange, [
                    .foregroundColor: NSColor.clear,
                    .font: ctx.latexMarkerFont,
                    .kern: -HeadingHelpers.textWidth(leadingText, font: ctx.latexMarkerFont)
                ]))
            }

            let anchorRange = NSRange(location: anchorLocation, length: 1)
            let anchorChar = ctx.nsText.substring(with: anchorRange)
            attrs.append((anchorRange, [
                .latexImage: image,
                .latexBounds: NSValue(rect: imageBounds),
                .latexIsBlock: true,
                .foregroundColor: NSColor.clear,
                .font: ctx.latexMarkerFont,
                .kern: imageBounds.width - HeadingHelpers.textWidth(anchorChar, font: ctx.latexMarkerFont)
            ]))

            let trailingStart = anchorLocation + 1
            let trailingLength = contentEnd - trailingStart
            if trailingLength > 0 {
                let trailingRange = NSRange(location: trailingStart, length: trailingLength)
                let trailingText = ctx.nsText.substring(with: trailingRange)
                attrs.append((trailingRange, [
                    .foregroundColor: NSColor.clear,
                    .font: ctx.latexMarkerFont,
                    .kern: -HeadingHelpers.textWidth(trailingText, font: ctx.latexMarkerFont)
                ]))
            }

            for (index, markerRange) in token.markerRanges.enumerated() {
                let markerText = markerTexts.indices.contains(index)
                    ? markerTexts[index]
                    : ctx.nsText.substring(with: markerRange)
                attrs.append((markerRange, [
                    .foregroundColor: NSColor.clear,
                    .font: ctx.latexMarkerFont,
                    .kern: -HeadingHelpers.textWidth(markerText, font: ctx.latexMarkerFont)
                ]))
            }

            // Hide whitespace between paragraph start and token start
            // (e.g. a space before "![[") so it doesn't affect line layout.
            let preTokenLength = token.range.location - paraRange.location
            if preTokenLength > 0 {
                let preTokenRange = NSRange(location: paraRange.location, length: preTokenLength)
                let preTokenText = ctx.nsText.substring(with: preTokenRange)
                attrs.append((preTokenRange, [
                    .foregroundColor: NSColor.clear,
                    .font: ctx.latexMarkerFont,
                    .kern: -HeadingHelpers.textWidth(preTokenText, font: ctx.latexMarkerFont)
                ]))
            }

        case .visibleSource(let imageGap):
            para.minimumLineHeight = max(para.minimumLineHeight, baseLineHeight)
            para.maximumLineHeight = max(para.maximumLineHeight, baseLineHeight)
            para.paragraphSpacing = max(para.paragraphSpacing, imageBounds.height + imageGap + paragraphSpacing)

            attrs.append((paraRange, [.paragraphStyle: para]))
            attrs.append((token.range, [
                .latexImage: image,
                .latexBounds: NSValue(rect: imageBounds),
                .latexIsBlock: true,
                .latexBlockOffsetY: baseLineHeight + imageGap
            ]))
            appendSecondaryMarkers(for: token, to: &attrs, theme: ctx.configuration.theme)
        }

        return true
    }
}

// MARK: - Whole-document & inline-only styling kept inline (small helpers)

extension MarkdownStyler {

    // MARK: Blockquotes >

    static func styleBlockquotes(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        let fencedCodeTokens = ctx.codeTokens.filter { $0.kind == .codeBlock }
        let baseQuoteIndent: CGFloat = 14
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: ctx.baseFont]).width
        let indentPerLevel = ctx.configuration.lists.indentPerLevel
        let softQuoteColor = ctx.configuration.theme.bodyText.withAlphaComponent(0.84)

        let scanRanges = ctx.scopedRanges ?? [ctx.fullRange]
        for scanRange in scanRanges where scanRange.location != NSNotFound && scanRange.length > 0 {
            let safeScanRange = NSIntersectionRange(scanRange, ctx.fullRange)
            guard safeScanRange.length > 0 else { continue }
            for match in MarkdownStyler.blockquoteRegex.matches(in: ctx.text, options: [], range: safeScanRange) {
                let markerRange = match.range(at: 2)
                guard markerRange.location != NSNotFound else { continue }
                if MarkdownDetection.isInsideCodeBlock(location: markerRange.location, codeTokens: fencedCodeTokens) {
                    continue
                }

                let wsRange = match.range(at: 1)
                let spacerRange = match.range(at: 3)
                let ws = ctx.nsText.substring(with: wsRange)
                let tabCount = ws.filter { $0 == "\t" }.count
                let spaceCount = ws.filter { $0 == " " }.count
                let firstLineIndent = baseQuoteIndent + CGFloat(tabCount) * indentPerLevel + CGFloat(spaceCount) * spaceWidth

                let markerEnd = spacerRange.location != NSNotFound ? NSMaxRange(spacerRange) : NSMaxRange(markerRange)
                let markerAndSpaceRange = NSRange(location: markerRange.location, length: markerEnd - markerRange.location)
                let paraRange = ctx.nsText.paragraphRange(for: match.range)
                let isActiveLine = isCaretInParagraph(ctx.caretLocation, paragraphRange: paraRange, text: ctx.nsText)

                let markerAndSpaceWidth: CGFloat = isActiveLine
                    ? (ctx.nsText.substring(with: markerAndSpaceRange) as NSString)
                        .size(withAttributes: [.font: ctx.baseFont]).width
                    : 0

                let quotePara = NSMutableParagraphStyle()
                quotePara.minimumLineHeight = max(
                    NoteMetrics.line,
                    ctx.baseDefaultLineHeight + ctx.configuration.paragraph.lineHeightExtraSpacing
                )
                quotePara.lineSpacing = NoteMetrics.lineSpacing
                quotePara.paragraphSpacing = max(ctx.baseParagraphSpacing, NoteMetrics.paragraphSpacing)
                quotePara.paragraphSpacingBefore = 2
                quotePara.lineBreakMode = .byWordWrapping
                quotePara.firstLineHeadIndent = firstLineIndent
                quotePara.headIndent = firstLineIndent + markerAndSpaceWidth

                attrs.append((paraRange, [
                    .paragraphStyle: quotePara,
                    .blockquoteBar: true
                ]))
                attrs.append((match.range, [.foregroundColor: softQuoteColor]))
                if isActiveLine {
                    attrs.append((markerRange, [.foregroundColor: ctx.configuration.theme.blockquoteAccent.withAlphaComponent(0.75)]))
                } else {
                    let smallSize = ctx.configuration.markers.hiddenMarkerFontSize
                    let smallFont = NSFont(name: ctx.fontName, size: smallSize) ?? NSFont.systemFont(ofSize: smallSize)
                    attrs.append((markerAndSpaceRange, [
                        .font: smallFont,
                        .foregroundColor: NSColor.clear,
                        .kern: -smallFont.pointSize
                    ]))
                }
            }
        }
        return attrs
    }

    // MARK: Horizontal Rules --- / *** / ___

    static func styleHorizontalRules(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        let scanRanges = ctx.scopedRanges ?? [ctx.fullRange]
        for scanRange in scanRanges where scanRange.location != NSNotFound && scanRange.length > 0 {
            let safeRange = NSIntersectionRange(scanRange, ctx.fullRange)
            guard safeRange.length > 0 else { continue }
            for hrMatch in MarkdownStyler.horizontalRuleStyleRegex.matches(in: ctx.text, range: safeRange) {
                if MarkdownDetection.isInsideCodeBlock(range: hrMatch.range, codeTokens: ctx.codeTokens) {
                    continue
                }
                let paraRange = ctx.nsText.paragraphRange(for: hrMatch.range)
                let isActiveLine = isCaretInParagraph(ctx.caretLocation, paragraphRange: paraRange, text: ctx.nsText)
                let rulePara = NSMutableParagraphStyle()
                rulePara.minimumLineHeight = ctx.baseDefaultLineHeight
                rulePara.paragraphSpacing = max(ctx.baseParagraphSpacing, NoteMetrics.paragraphSpacing)
                attrs.append((hrMatch.range, [.paragraphStyle: rulePara]))
                if isActiveLine {
                    attrs.append((hrMatch.range, [
                        .foregroundColor: ctx.configuration.theme.mutedText,
                        .strikethroughStyle: NSUnderlineStyle.thick.rawValue,
                        .strikethroughColor: NSColor.clear
                    ]))
                } else {
                    attrs.append((hrMatch.range, [
                        .foregroundColor: NSColor.clear,
                        .strikethroughStyle: NSUnderlineStyle.thick.rawValue,
                        .strikethroughColor: NSColor.clear,
                        .horizontalRuleLine: true
                    ]))
                }
            }
        }
        return attrs
    }

    // MARK: Bullet Dots for Unordered Lists

    private static let unorderedBulletRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)([-*])([ \t]++)(?!\[[ xX]\](?:[ \t]|$))"#,
        options: [.anchorsMatchLines]
    )

    static func styleBulletMarkers(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        let scanRanges = ctx.scopedRanges ?? [ctx.fullRange]
        for scanRange in scanRanges where scanRange.location != NSNotFound && scanRange.length > 0 {
            let safeScanRange = NSIntersectionRange(scanRange, ctx.fullRange)
            guard safeScanRange.length > 0 else { continue }
            for match in unorderedBulletRegex.matches(in: ctx.text, options: [], range: safeScanRange) {
                let markerRange = match.range(at: 2)
                guard markerRange.location != NSNotFound else { continue }
                if MarkdownDetection.isInsideCodeBlock(range: markerRange, codeTokens: ctx.codeTokens) {
                    continue
                }
                attrs.append((markerRange, [
                    .foregroundColor: NSColor.clear,
                    .bulletDot: true
                ]))
            }
        }
        return attrs
    }

    private static func isCaretInParagraph(_ caretLocation: Int, paragraphRange: NSRange, text: NSString) -> Bool {
        let start = paragraphRange.location
        var end = NSMaxRange(paragraphRange)
        if end > start && end <= text.length && text.character(at: end - 1) == 0x0A {
            end -= 1
        }
        return caretLocation >= start && caretLocation <= end
    }

    // MARK: Incomplete Link Brackets

    static func styleIncompleteLinkBrackets(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        let scanRanges = ctx.scopedRanges ?? [ctx.fullRange]
        for scanRange in scanRanges where scanRange.location != NSNotFound && scanRange.length > 0 {
            let safeRange = NSIntersectionRange(scanRange, ctx.fullRange)
            guard safeRange.length > 0 else { continue }
            for regex in MarkdownStyler.incompleteLinkRegexes {
                for match in regex.matches(in: ctx.text, options: [], range: safeRange) {
                    let matchRange = match.range
                    if MarkdownDetection.isInsideCodeBlock(range: matchRange, codeTokens: ctx.codeTokens) { continue }
                    let substring = ctx.nsText.substring(with: matchRange)
                    for (i, char) in substring.enumerated() {
                        let location = matchRange.location + i
                        if char == "[" || char == "]" || char == "(" || char == ")" {
                            let markerRange = NSRange(location: location, length: 1)
                            attrs.append((markerRange, [.foregroundColor: ctx.configuration.theme.mutedText]))
                        } else {
                            let contentRange = NSRange(location: location, length: 1)
                            attrs.append((contentRange, [.foregroundColor: ctx.configuration.theme.incompleteLink.withAlphaComponent(ctx.configuration.link.incompleteLinkAlpha)]))
                        }
                    }
                }
            }
        }
        return attrs
    }

    // MARK: Shrink / Hide Inactive Markers

    static func shrinkInactiveMarkers(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        let smallSize = ctx.configuration.markers.hiddenMarkerFontSize
        let smallFont = NSFont(name: ctx.fontName, size: smallSize) ?? NSFont.systemFont(ofSize: smallSize)
        for (i, token) in ctx.tokens.enumerated() where !ctx.activeTokenIndices.contains(i) {
            if token.kind == .codeBlock || token.kind == .inlineCode || token.kind == .inlineLatex || token.kind == .imageEmbed {
                continue
            }
            if !intersectsScope(token.range, scopedRanges: ctx.scopedRanges) {
                continue
            }
            if token.kind != .strikethrough,
               MarkdownDetection.isInsideCodeBlock(range: token.range, codeTokens: ctx.codeTokens) {
                continue
            }
            if token.kind == .link && token.markerRanges.count >= 4 {
                let openParen = token.markerRanges[2]
                let closeParen = token.markerRanges[3]
                let hideRange = NSRange(
                    location: openParen.location,
                    length: (closeParen.location + closeParen.length) - openParen.location
                )
                attrs.append((hideRange, [
                    .font: smallFont,
                    .foregroundColor: NSColor.clear
                ]))
            }
            for m in token.markerRanges {
                attrs.append((m, [
                    .font: smallFont,
                    .kern: -smallFont.pointSize
                ]))
            }
        }
        return attrs
    }
}

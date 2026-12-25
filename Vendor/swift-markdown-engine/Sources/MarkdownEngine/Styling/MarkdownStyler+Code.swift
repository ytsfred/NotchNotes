//
//  MarkdownStyler+Code.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Fenced code blocks and inline code spans.
//

import AppKit
import Foundation

extension MarkdownStyler {

    // MARK: Fenced Code Blocks

    static func styleCodeBlocks(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        for (idx, token) in ctx.tokens.enumerated() where token.kind == .codeBlock {
            guard intersectsScope(token.range, scopedRanges: ctx.scopedRanges) else { continue }
            let codeContent = ctx.nsText.substring(with: token.contentRange)
            let isActive = ctx.activeTokenIndices.contains(idx)
            let language = MarkdownTokenizer.extractLanguage(from: token, in: ctx.text)
            attrs.append((token.range, [
                .font: ctx.codeFont,
                .backgroundColor: ctx.codeBackgroundColor,
                .paragraphStyle: ctx.codeParagraphStyle,
                .codeBlockEdge: 0
            ]))

            if !codeContent.isEmpty,
               let highlighted = ctx.services.syntaxHighlighter.highlight(code: codeContent, language: language) {
                highlighted.enumerateAttributes(in: NSRange(location: 0, length: highlighted.length)) { highlightAttrs, range, _ in
                    guard let foregroundColor = highlightAttrs[.foregroundColor] else { return }
                    let absoluteRange = NSRange(location: token.contentRange.location + range.location, length: range.length)
                    attrs.append((absoluteRange, [.foregroundColor: foregroundColor]))
                }
            }
            let markerAttributes: [NSAttributedString.Key: Any] = isActive
                ? [.foregroundColor: ctx.configuration.theme.mutedText, .font: ctx.codeFont]
                : [.foregroundColor: NSColor.clear, .font: ctx.hiddenMarkerFont]
            if token.markerRanges.count >= 2 {
                var openAttrs = markerAttributes
                openAttrs[.codeBlockEdge] = 1
                var closeAttrs = markerAttributes
                closeAttrs[.codeBlockEdge] = 2
                attrs.append((token.markerRanges[0], openAttrs))
                attrs.append((token.markerRanges[1], closeAttrs))
                for extra in token.markerRanges.dropFirst(2) {
                    attrs.append((extra, markerAttributes))
                }
            } else if let onlyMarker = token.markerRanges.first {
                var bothAttrs = markerAttributes
                bothAttrs[.codeBlockEdge] = 3
                attrs.append((onlyMarker, bothAttrs))
            }
        }
        return attrs
    }

    // MARK: Inline Code

    static func styleInlineCode(_ ctx: StylingContext) -> [StyledRange] {
        var attrs: [StyledRange] = []
        for (idx, token) in ctx.tokens.enumerated() where token.kind == .inlineCode {
            guard intersectsScope(token.range, scopedRanges: ctx.scopedRanges) else { continue }
            let isActive = ctx.activeTokenIndices.contains(idx)
            attrs.append((token.contentRange, [
                .font: ctx.codeFont,
                .foregroundColor: ctx.configuration.theme.inlineCodeText,
                .inlineCodePill: true
            ]))
            let inlineMarkerAttributes: [NSAttributedString.Key: Any] = isActive
                ? [
                    .foregroundColor: ctx.configuration.theme.mutedText,
                    .font: ctx.codeFont
                ]
                : [
                    .foregroundColor: NSColor.clear,
                    .font: ctx.inlineMarkerFont,
                    .kern: -ctx.inlineMarkerFont.pointSize
                ]
            token.markerRanges.forEach { attrs.append(($0, inlineMarkerAttributes)) }
        }
        return attrs
    }
}

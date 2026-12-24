//
//  MarkdownListHandler.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// Makes list editing feel natural by continuing items, handling indentation,
// and applying spacing/alignment that keeps lists easy to read.
import AppKit

struct MarkdownLists {
    static func performEdit(_ textView: NSTextView, replace range: NSRange, with string: String) {
        let ns = textView.string as NSString
        let loc = min(range.location, ns.length)
        let maxLen = ns.length - loc
        let len = min(range.length, max(0, maxLen))
        let safeRange = NSRange(location: loc, length: len)

        if let coord = textView.delegate as? NativeTextViewWrapper.Coordinator { coord.isProgrammaticEdit = true }
        defer {
            if let coord = textView.delegate as? NativeTextViewWrapper.Coordinator { coord.isProgrammaticEdit = false }
        }

        guard textView.shouldChangeText(in: safeRange, replacementString: string) else { return }
        textView.textStorage?.replaceCharacters(in: safeRange, with: string)
        textView.didChangeText()
    }

    private static let fence = try! NSRegularExpression(pattern: #"^ {0,3}```"#, options: .anchorsMatchLines)
    /// Single-call IME newline + auto list prefix (e.g. WeType inserting `"\n- "` / `"\r- "` / `"\n• "` on Return).
    private static let imeNewlineWithListPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:\r\n|\r|\n)[ \t]*(?:[-*•]|(?:\d+|a)\.)[ \t]+$"#
    )
    /// Atomic multi-character list prefix injected immediately after Return (e.g. WeType `appendListPrefixIfNeed`).
    private static let imeAtomicListPrefixRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:[-*•]|(?:\d+|a)\.)[ \t]+$"#
    )
    static let listRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*((?:(\d+|a)\.|[-*•])(?:[ \t]+\[[ xX]\](?:[ \t]+|$)|[ \t]+))"#
    )
    static let tabListRegex = try! NSRegularExpression(
        pattern: #"^[ \t]*((?:(\d+|a)\.|[-*•])(?:[ \t]+\[[ xX]\])?[ \t]+)"#
    )
    static let blockquoteRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(>[ \t]*)"#)
    static let dashNoSpaceRegex = try! NSRegularExpression(pattern: #"^[ \t]*-(?!\s)"#)
    static let leadingWhitespaceRegex = try! NSRegularExpression(pattern: #"^[ \t]*"#)
    static let taskPrefixRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)((?:(?:\d+|a)\.|[-*•])[ \t]+\[[ xX]\](?:[ \t]+|$))"#
    )
    static let renderedTaskPrefixRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)((?:(?:\d+|a)\.|[-*•])[ \t]+\[[ xX]\][ \t]+)"#
    )
    static let bulletPrefixRegex = try! NSRegularExpression(pattern: #"^([ \t]*)([-*•][ \t]+)"#)
    static let orderedPrefixRegex = try! NSRegularExpression(pattern: #"^([ \t]*)((?:\d+|a)\.[ \t]+)"#)
    static let quotePrefixRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(>[ \t]+)"#)
    static let headingPrefixRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(#{1,6}[ \t]+)"#)
    static let horizontalRuleRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(-{3,}[ \t]*)$"#)
    static let orderedListParagraphRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)((?:\d+|a)\.(?:[ \t]+\[[ xX]\])?[ \t]+)(.*)$"#,
        options: [.anchorsMatchLines]
    )
    static let bulletListParagraphRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)([-*•](?:[ \t]+\[[ xX]\])?[ \t]+)(.*)$"#,
        options: [.anchorsMatchLines]
    )

    static func indentLevel(from leadingWhitespace: String) -> Int {
        let tabCount = leadingWhitespace.filter { $0 == "\t" }.count
        let spaceCount = leadingWhitespace.filter { $0 == " " }.count
        return tabCount + (spaceCount / 2)
    }

    // MARK: - Paragraph Attributes for List Styling

    static func paragraphAttributes(
        for text: String,
        baseFont: NSFont,
        nsText: NSString,
        fullRange: NSRange,
        scopedRanges: [NSRange]? = nil,
        listsEnabled: Bool,
        defaultLineHeight: CGFloat,
        defaultParagraphSpacing: CGFloat,
        configuration: MarkdownEditorConfiguration = .default
    ) -> [(range: NSRange, attributes: [NSAttributedString.Key: Any])] {
        var attributesList: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        guard listsEnabled else { return attributesList }

        let indentPerLevel = configuration.lists.indentPerLevel
        let lineHeight = max(NoteMetrics.line, ceil(defaultLineHeight))
        func applyListMatches(_ matches: [NSTextCheckingResult]) {
            for match in matches {
                let ps = NSMutableParagraphStyle()
                ps.minimumLineHeight = lineHeight
                ps.maximumLineHeight = lineHeight
                ps.lineSpacing = NoteMetrics.lineSpacing
                ps.paragraphSpacing = NoteMetrics.paragraphSpacing
                ps.paragraphSpacingBefore = 0
                let wsRange = match.range(at: 1)
                let markerRange = match.range(at: 2)
                let ws = nsText.substring(with: wsRange)
                let depth = CGFloat(indentLevel(from: ws)) * indentPerLevel
                ps.tabStops = []
                ps.defaultTabInterval = indentPerLevel
                ps.headIndent = depth + NoteMetrics.column
                attributesList.append((match.range, [.paragraphStyle: ps]))

                // Keep real source characters selectable. Distribute the remaining
                // column width across the invisible prefix, never the body.
                let marker = nsText.substring(with: markerRange)
                let task = marker.contains("[")
                let orderedMarkerFont = MarkdownStyler.isSystemFontName(baseFont.fontName)
                    ? NSFont.monospacedDigitSystemFont(ofSize: baseFont.pointSize, weight: .regular)
                    : baseFont
                let font = task ? NSFont.systemFont(ofSize: 8) : orderedMarkerFont
                let ordered = !task && marker.contains(".")
                let useBaseFontForTrailingSpace = ordered || task
                let width: CGFloat
                if useBaseFontForTrailingSpace, markerRange.length > 1 {
                    let prefixStr = nsText.substring(with: NSRange(location: markerRange.location, length: markerRange.length - 1))
                    let spaceStr = nsText.substring(with: NSRange(location: NSMaxRange(markerRange) - 1, length: 1))
                    width = HeadingHelpers.textWidth(prefixStr, font: font) + HeadingHelpers.textWidth(spaceStr, font: baseFont)
                } else {
                    width = HeadingHelpers.textWidth(marker, font: font)
                }
                let kern = (NoteMetrics.column - width) / CGFloat(markerRange.length - 1)
                attributesList.append((markerRange, [
                    .font: font, .foregroundColor: configuration.theme.mutedText
                ]))
                let adjustable = NSRange(location: markerRange.location, length: markerRange.length - 1)
                attributesList.append((adjustable, [.kern: kern]))
                if useBaseFontForTrailingSpace {
                    let space = NSRange(location: NSMaxRange(markerRange) - 1, length: 1)
                    attributesList.append((space, [.font: baseFont]))
                }
                if wsRange.length > 0 && !ws.contains("\t") {
                    let spacing = depth / CGFloat(wsRange.length) - HeadingHelpers.textWidth(" ", font: baseFont)
                    attributesList.append((wsRange, [.kern: spacing]))
                }
            }
        }

        let body = NSMutableParagraphStyle()
        body.minimumLineHeight = lineHeight
        body.maximumLineHeight = lineHeight
        body.lineSpacing = NoteMetrics.lineSpacing
        body.paragraphSpacing = NoteMetrics.paragraphSpacing
        body.paragraphSpacingBefore = 0
        let scanRanges = scopedRanges ?? [fullRange]
        for scanRange in scanRanges where scanRange.location != NSNotFound && scanRange.length > 0 {
            let safeRange = NSIntersectionRange(scanRange, fullRange)
            guard safeRange.length > 0 else { continue }
            var location = safeRange.location
            while location < NSMaxRange(safeRange) {
                let line = nsText.lineRange(for: NSRange(location: location, length: 0))
                if line.length > 1 || nsText.character(at: location) != 10 {
                    attributesList.append((line, [.paragraphStyle: body]))
                }
                location = NSMaxRange(line)
            }
            applyListMatches(orderedListParagraphRegex.matches(in: text, options: [], range: safeRange))
            applyListMatches(bulletListParagraphRegex.matches(in: text, options: [], range: safeRange))
        }
        return attributesList
    }

    // MARK: - Input Handling

    static func handleInsertion(textView: NSTextView, affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let replacementString = replacementString else { return true }

        let nativeTV = textView as? NativeTextView
        let isPasting = nativeTV?.isPastingText == true
        if let recent = nativeTV?.recentListReturn {
            let isFresh = (ProcessInfo.processInfo.systemUptime - recent.timestamp) <= 0.35
            nativeTV?.recentListReturn = nil
            if isFresh,
               !isPasting,
               affectedCharRange.length == 0,
               affectedCharRange.location == recent.caret,
               replacementString.utf16.count >= 2,
               imeAtomicListPrefixRegex.firstMatch(
                   in: replacementString,
                   range: NSRange(location: 0, length: replacementString.utf16.count)
               ) != nil {
                return false
            }
        }

        // Wrap non-empty selection when typing Markdown inline delimiter characters.
        if affectedCharRange.length > 0,
           replacementString.count == 1,
           let ch = replacementString.first,
           ch == "*" || ch == "_" || ch == "`" || ch == "~" || ch == "=" {
            let nsText = textView.string as NSString
            if affectedCharRange.location + affectedCharRange.length <= nsText.length {
                let selected = nsText.substring(with: affectedCharRange)
                if !selected.contains("\n") {
                    let marker = String(ch)
                    let wrapped = "\(marker)\(selected)\(marker)"
                    MarkdownLists.performEdit(textView, replace: affectedCharRange, with: wrapped)
                    textView.setSelectedRange(NSRange(
                        location: affectedCharRange.location + marker.utf16.count,
                        length: (selected as NSString).length
                    ))
                    return false
                }
            }
        }

        // Fast path: skip the expensive isInsideCodeBlock scan for ordinary typing.
        // Use UTF-16 length so "\r\n" (single Swift grapheme cluster) is never skipped.
        if replacementString.utf16.count == 1,
           let ch = replacementString.first,
           ch != "[" && ch != "(" && ch != "{" &&
           ch != "\t" && ch != "\n" && ch != "\r" {
            return true
        }

        let activeConfig = (textView as? NativeTextView)?.configuration ?? .default
        let listsEnabled = activeConfig.lists.helpersEnabled
        let autoClosePairsEnabled = activeConfig.lists.autoClosePairsEnabled

        func insertAutoPair(open openChar: String, close closeChar: String) -> Bool {
            let insertionLocation = affectedCharRange.location
            MarkdownLists.performEdit(textView, replace: affectedCharRange, with: "\(openChar)\(closeChar)")
            textView.setSelectedRange(NSRange(location: insertionLocation + openChar.count, length: 0))
            return false
        }

        let isInCodeBlock = textView.string.contains("`")
            ? MarkdownDetection.isInsideCodeBlock(location: affectedCharRange.location, in: textView.string)
            : false

        // Autocomplete Obsidian-style node brackets and single square brackets
        if replacementString == "[" {
            guard autoClosePairsEnabled && !isInCodeBlock else { return true }
            let nsText = textView.string as NSString
            let insertionLocation = affectedCharRange.location
            if insertionLocation > 0 {
                let prevChar = nsText.substring(with: NSRange(location: insertionLocation - 1, length: 1))
                if prevChar == "[" {
                    let hasAutoCloseBracket = insertionLocation < nsText.length
                        && nsText.substring(with: NSRange(location: insertionLocation, length: 1)) == "]"
                    if hasAutoCloseBracket {
                        // Collapse auto-paired "[]" into "[[]]" without changing surrounding text.
                        MarkdownLists.performEdit(
                            textView,
                            replace: NSRange(location: insertionLocation - 1, length: 2),
                            with: "[[]]"
                        )
                    } else {
                        // If the char to the right is not "]" (e.g. newline), do not delete it.
                        MarkdownLists.performEdit(textView, replace: affectedCharRange, with: "[]]")
                    }
                    textView.setSelectedRange(NSRange(location: insertionLocation + 1, length: 0))
                    return false
                }
            }
            return insertAutoPair(open: "[", close: "]")
        }

        // Autocomplete parentheses / braces
        if replacementString == "(" || replacementString == "{" {
            guard autoClosePairsEnabled && !isInCodeBlock else { return true }
            let closeChar = (replacementString == "(") ? ")" : "}"
            return insertAutoPair(open: replacementString, close: closeChar)
        }

        // TAB: indent list items (skip in code blocks)
        if replacementString == "\t" && !isInCodeBlock {
            guard listsEnabled else { return true }
            let nsText = textView.string as NSString
            let insertionLocation = affectedCharRange.location
            let safeLocTAB = min(affectedCharRange.location, nsText.length)
            let currentLineRange = nsText.lineRange(for: NSRange(location: safeLocTAB, length: 0))
            let currentLine = nsText.substring(with: currentLineRange)
            if let match = MarkdownLists.tabListRegex.firstMatch(in: currentLine, range: NSRange(location: 0, length: currentLine.utf16.count)) {
                if let wsMatch = MarkdownLists.leadingWhitespaceRegex.firstMatch(in: currentLine, range: NSRange(location: 0, length: currentLine.utf16.count)) {
                    let ws = (currentLine as NSString).substring(with: wsMatch.range)
                    let level = MarkdownLists.indentLevel(from: ws)
                    if level >= activeConfig.lists.maximumNestingLevel {
                        return false
                    }
                }
                if match.range(at: 2).location != NSNotFound {
                    let leadingWhitespace = MarkdownLists.leadingWhitespaceRegex.firstMatch(
                        in: currentLine,
                        range: NSRange(location: 0, length: currentLine.utf16.count)
                    )?.range ?? NSRange(location: 0, length: 0)
                    let numberRange = match.range(at: 2)
                    let prefixRange = NSRange(
                        location: currentLineRange.location + leadingWhitespace.location,
                        length: leadingWhitespace.length + numberRange.length
                    )
                    let originalPrefix = (currentLine as NSString).substring(with: NSRange(
                        location: leadingWhitespace.location,
                        length: leadingWhitespace.length
                    ))
                    let replacement = "\t" + originalPrefix + "a"
                    let oldCaretOffset = insertionLocation - prefixRange.location
                    MarkdownLists.performEdit(textView, replace: prefixRange, with: replacement)
                    let newCaretOffset = oldCaretOffset >= prefixRange.length
                        ? replacement.utf16.count + oldCaretOffset - prefixRange.length
                        : oldCaretOffset
                    textView.setSelectedRange(NSRange(
                        location: max(0, prefixRange.location + newCaretOffset),
                        length: 0
                    ))
                } else {
                    MarkdownLists.performEdit(textView, replace: NSRange(location: currentLineRange.location, length: 0), with: "\t")
                    textView.setSelectedRange(NSRange(location: insertionLocation + 1, length: 0))
                }
                return false
            }
            if MarkdownLists.dashNoSpaceRegex.firstMatch(in: currentLine, range: NSRange(location: 0, length: currentLine.utf16.count)) != nil {
                if let wsMatch = MarkdownLists.leadingWhitespaceRegex.firstMatch(in: currentLine, range: NSRange(location: 0, length: currentLine.utf16.count)) {
                    let ws = (currentLine as NSString).substring(with: wsMatch.range)
                    let level = MarkdownLists.indentLevel(from: ws)
                    if level >= activeConfig.lists.maximumNestingLevel { return false }
                }
                MarkdownLists.performEdit(textView, replace: NSRange(location: currentLineRange.location, length: 0), with: "\t")
                textView.setSelectedRange(NSRange(location: insertionLocation + 1, length: 0))
                return false
            }
            return true
        }

        // ENTER: code fence completion, blockquote continuation/exit, and list continuation/exit
        let isSingleNewline = replacementString == "\n"
            || replacementString == "\r"
            || replacementString == "\r\n"
        let startsWithNewline = replacementString.utf16.first == 10 || replacementString.utf16.first == 13
        let isIMENewlineWithListPrefix = !isPasting
            && !isSingleNewline
            && startsWithNewline
            && imeNewlineWithListPrefixRegex.firstMatch(
                in: replacementString,
                range: NSRange(location: 0, length: replacementString.utf16.count)
            ) != nil

        if isSingleNewline || isIMENewlineWithListPrefix {
            let nsText = textView.string as NSString
            let safeLocENTER = min(affectedCharRange.location, nsText.length)
            let currentLineRange = nsText.lineRange(for: NSRange(location: safeLocENTER, length: 0))
            let currentLine = nsText.substring(with: currentLineRange).trimmingCharacters(in: .whitespacesAndNewlines)

            if isSingleNewline, currentLine.range(of: "^```\\w*$", options: .regularExpression) != nil {
                let textBeforeLine = nsText.substring(to: currentLineRange.location)
                let openingCount = textBeforeLine.components(separatedBy: "```").count - 1
                let afterLineStart = currentLineRange.location + currentLineRange.length
                let hasClosingAfter: Bool = {
                    guard afterLineStart < nsText.length else { return false }
                    return nsText.substring(from: afterLineStart).contains("```")
                }()
                let lineEnd = currentLineRange.location + max(0, currentLineRange.length - 1)
                let cursorAtLineEnd = affectedCharRange.location >= lineEnd

                if openingCount.isMultiple(of: 2) && cursorAtLineEnd && !hasClosingAfter {
                    let insertionLocation = affectedCharRange.location
                    let completion = "\n\n```"
                    MarkdownLists.performEdit(textView, replace: affectedCharRange, with: completion)
                    textView.setSelectedRange(NSRange(location: insertionLocation + 1, length: 0))
                    return false
                }
            }

            // Skip blockquote & list continuation in code blocks
            guard listsEnabled && !isInCodeBlock else { return true }
            // The tokenizer only recognizes closed, flush-left fences.
            if textView.string.contains("```"),
               !fence.numberOfMatches(in: textView.string, range: NSRange(location: 0, length: currentLineRange.location)).isMultiple(of: 2) {
                return true
            }
            let listLine = nsText.substring(with: currentLineRange)

            // Blockquote continuation / empty-line exit
            if isSingleNewline, let quoteMatch = MarkdownLists.blockquoteRegex.firstMatch(
                in: listLine,
                range: NSRange(location: 0, length: listLine.utf16.count)
            ) {
                let contentStart = quoteMatch.range.location + quoteMatch.range.length
                let contentLength = listLine.utf16.count - contentStart
                let contentRangeLocal = NSRange(location: contentStart, length: contentLength)
                let contentText = (listLine as NSString)
                    .substring(with: contentRangeLocal)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if contentText.isEmpty {
                    let removalLengthRaw = quoteMatch.range.location + quoteMatch.range.length
                    let lineEnd = currentLineRange.location + currentLineRange.length
                    let hasNewline = currentLineRange.length > 0
                        && (textView.string as NSString).substring(with: NSRange(location: lineEnd - 1, length: 1)) == "\n"
                    let maxBodyLen = hasNewline ? currentLineRange.length - 1 : currentLineRange.length
                    let removalLength = min(removalLengthRaw, maxBodyLen)
                    let removalRange = NSRange(location: currentLineRange.location, length: removalLength)
                    MarkdownLists.performEdit(textView, replace: removalRange, with: "")
                    textView.setSelectedRange(NSRange(location: currentLineRange.location, length: 0))
                    return false
                }

                let markerDocStart = currentLineRange.location + quoteMatch.range(at: 1).length
                if affectedCharRange.location <= markerDocStart {
                    return true
                }

                let leadingWhitespace = (listLine as NSString).substring(with: quoteMatch.range(at: 1))
                let newQuoteLine = "\n" + leadingWhitespace + "> "
                MarkdownLists.performEdit(textView, replace: affectedCharRange, with: newQuoteLine)
                textView.setSelectedRange(
                    NSRange(location: affectedCharRange.location + newQuoteLine.utf16.count, length: 0)
                )
                return false
            }

            if let match = MarkdownLists.listRegex.firstMatch(in: listLine, range: NSRange(location: 0, length: listLine.utf16.count)) {
                let line = listLine as NSString
                let indent = line.substring(to: match.range(at: 1).location)
                let marker = line.substring(with: match.range(at: 1))
                let task = marker.contains("[")
                let ordered = match.range(at: 2).location != NSNotFound
                let label = ordered ? line.substring(with: match.range(at: 2)) : String(marker.prefix(1))
                let number = Int(label)
                let contentStart = NSMaxRange(match.range)
                let start = currentLineRange.location
                let empty = line.substring(from: contentStart).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                func prefix(_ whitespace: String, _ value: String) -> String {
                    whitespace + value + (ordered ? ". " : " ") + (task ? "[ ] " : "")
                }

                var edit = affectedCharRange
                var insertion: String
                var caret: Int
                var nextNumber: Int?
                if empty {
                    edit = NSRange(location: start, length: contentStart)
                    insertion = ""
                    if !indent.isEmpty {
                        let parent = String(indent.dropLast(indent.hasSuffix("  ") ? 2 : 1))
                        var parentLabel = label
                        if ordered {
                            parentLabel = parent.isEmpty ? "1" : "a"
                            var offset = start
                            while offset > 0 {
                                let range = nsText.lineRange(for: NSRange(location: offset - 1, length: 0))
                                offset = range.location
                                let previous = nsText.substring(with: range)
                                guard let item = listRegex.firstMatch(in: previous, range: NSRange(location: 0, length: range.length)) else { break }
                                if item.range(at: 1).location > parent.utf16.count { continue }
                                if item.range(at: 1).location == parent.utf16.count,
                                   item.range(at: 2).location != NSNotFound,
                                   let n = Int((previous as NSString).substring(with: item.range(at: 2))), n < Int.max {
                                    parentLabel = String(n + 1)
                                }
                                break
                            }
                        }
                        insertion = prefix(parent, parentLabel)
                    }
                    caret = start + insertion.utf16.count
                } else {
                    let next = number.flatMap { $0 < Int.max ? $0 + 1 : nil }
                    let following = prefix(indent, next.map(String.init) ?? label)
                    if affectedCharRange.location <= start + contentStart
                        && NSMaxRange(affectedCharRange) <= start + contentStart {
                        let above = prefix(indent, label)
                        let original: String = next.map { indent + String($0) + String(marker.dropFirst(label.count)) }
                            ?? (indent + marker)
                        edit = NSRange(location: start, length: contentStart)
                        insertion = above + "\n" + original
                        caret = start + above.utf16.count
                    } else {
                        if affectedCharRange.location > start && affectedCharRange.location < start + contentStart {
                            let end = NSMaxRange(affectedCharRange)
                            edit = NSRange(location: start + contentStart, length: max(0, end - (start + contentStart)))
                        }
                        insertion = "\n" + following
                        caret = edit.location + insertion.utf16.count
                    }
                    nextNumber = next
                }

                // Include following sibling numbers in the same undoable replacement.
                var offset = NSMaxRange(currentLineRange)
                while let n = nextNumber, n < Int.max, offset < nsText.length, offset >= NSMaxRange(edit) {
                    let range = nsText.lineRange(for: NSRange(location: offset, length: 0))
                    let sibling = nsText.substring(with: range)
                    guard let item = listRegex.firstMatch(in: sibling, range: NSRange(location: 0, length: range.length)) else { break }
                    offset = NSMaxRange(range)
                    if item.range(at: 1).location > indent.utf16.count { continue }
                    guard sibling.hasPrefix(indent), item.range(at: 1).location == indent.utf16.count,
                          item.range(at: 2).location != NSNotFound,
                          Int((sibling as NSString).substring(with: item.range(at: 2))) == n else { break }
                    let digits = item.range(at: 2)
                    let end = range.location + digits.location
                    insertion += nsText.substring(with: NSRange(location: NSMaxRange(edit), length: end - NSMaxRange(edit))) + String(n + 1)
                    edit.length = end + digits.length - edit.location
                    nextNumber = n + 1
                }
                textView.breakUndoCoalescing()
                performEdit(textView, replace: edit, with: insertion)
                textView.breakUndoCoalescing()
                textView.setSelectedRange(NSRange(location: caret, length: 0))
                nativeTV?.recentListReturn = (
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    caret: caret
                )
                return false
            }
        }

        return true
    }

    // MARK: - Atomic Block Prefix Backspace & Task Checkbox Navigation

    static func renderedTaskPrefixBounds(
        in nsText: NSString,
        at location: Int
    ) -> (markerStart: Int, contentStart: Int)? {
        guard nsText.length > 0 else { return nil }
        let safeLoc = min(max(0, location), nsText.length)
        let lineRange = nsText.lineRange(for: NSRange(location: safeLoc, length: 0))
        var lineBodyLength = lineRange.length
        while lineBodyLength > 0 {
            let ch = nsText.character(at: lineRange.location + lineBodyLength - 1)
            if ch == 0x0A || ch == 0x0D {
                lineBodyLength -= 1
            } else {
                break
            }
        }
        guard lineBodyLength > 0 else { return nil }
        let lineBody = nsText.substring(with: NSRange(location: lineRange.location, length: lineBodyLength))
        guard let match = renderedTaskPrefixRegex.firstMatch(
            in: lineBody,
            range: NSRange(location: 0, length: lineBodyLength)
        ) else {
            return nil
        }

        let markerStart = lineRange.location + match.range(at: 1).length
        let rawString = nsText as String
        if rawString.contains("`"),
           MarkdownDetection.isInsideCodeBlock(location: markerStart, in: rawString) {
            return nil
        }
        let contentStart = markerStart + match.range(at: 2).length
        return (markerStart: markerStart, contentStart: contentStart)
    }

    static func handleHorizontalArrow(textView: NSTextView, movingLeft: Bool) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        let selRange = textView.selectedRange()
        guard selRange.length == 0 else { return false }
        let nsText = textView.string as NSString
        guard let bounds = renderedTaskPrefixBounds(in: nsText, at: selRange.location) else {
            return false
        }

        if movingLeft {
            if selRange.location > bounds.markerStart && selRange.location <= bounds.contentStart {
                textView.setSelectedRange(NSRange(location: bounds.markerStart, length: 0))
                return true
            }
        } else {
            if selRange.location >= bounds.markerStart && selRange.location < bounds.contentStart {
                textView.setSelectedRange(NSRange(location: bounds.contentStart, length: 0))
                return true
            }
        }
        return false
    }

    static func handleDeleteBackward(textView: NSTextView) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        let activeConfig = (textView as? NativeTextView)?.configuration ?? .default
        guard activeConfig.lists.helpersEnabled else { return false }

        let selRange = textView.selectedRange()
        guard selRange.length == 0, selRange.location > 0 else { return false }

        let rawString = textView.string
        if rawString.contains("`"),
           MarkdownDetection.isInsideCodeBlock(location: selRange.location, in: rawString) {
            return false
        }

        let nsText = rawString as NSString
        let caretLoc = min(selRange.location, nsText.length)
        let lineRange = nsText.lineRange(for: NSRange(location: caretLoc, length: 0))
        var lineBodyLength = lineRange.length
        while lineBodyLength > 0 {
            let ch = nsText.character(at: lineRange.location + lineBodyLength - 1)
            if ch == 0x0A || ch == 0x0D {
                lineBodyLength -= 1
            } else {
                break
            }
        }
        guard lineBodyLength > 0 else { return false }

        let lineBody = nsText.substring(with: NSRange(location: lineRange.location, length: lineBodyLength))
        let fullLineBodyRange = NSRange(location: 0, length: lineBodyLength)
        let caretOffset = caretLoc - lineRange.location

        func deletePrefix(wsEnd: Int, prefixEnd: Int) -> Bool {
            let removalRange: NSRange
            if prefixEnd == lineBodyLength {
                removalRange = NSRange(location: lineRange.location, length: prefixEnd)
            } else {
                removalRange = NSRange(location: lineRange.location + wsEnd, length: prefixEnd - wsEnd)
            }
            guard removalRange.length > 0 else { return false }
            MarkdownLists.performEdit(textView, replace: removalRange, with: "")
            textView.setSelectedRange(NSRange(location: removalRange.location, length: 0))
            return true
        }

        // 1. Task checkboxes (`- [ ] `, `- [x] `, `* [ ] `, `1. [ ] `, or bare `- [ ]` at EOL)
        if let match = taskPrefixRegex.firstMatch(in: lineBody, range: fullLineBodyRange) {
            let wsEnd = match.range(at: 1).length
            let prefixEnd = wsEnd + match.range(at: 2).length
            if caretOffset > wsEnd && caretOffset <= prefixEnd {
                return deletePrefix(wsEnd: wsEnd, prefixEnd: prefixEnd)
            }
            return false
        }

        // 2. Unordered bullets (`- `, `* `, `• `)
        if let match = bulletPrefixRegex.firstMatch(in: lineBody, range: fullLineBodyRange) {
            let wsEnd = match.range(at: 1).length
            let prefixEnd = wsEnd + match.range(at: 2).length
            if caretOffset > wsEnd && caretOffset <= prefixEnd {
                return deletePrefix(wsEnd: wsEnd, prefixEnd: prefixEnd)
            }
            return false
        }

        // 3. Ordered lists (`1. `, `12. `, `a. `)
        if let match = orderedPrefixRegex.firstMatch(in: lineBody, range: fullLineBodyRange) {
            let wsEnd = match.range(at: 1).length
            let prefixEnd = wsEnd + match.range(at: 2).length
            if caretOffset == prefixEnd {
                return deletePrefix(wsEnd: wsEnd, prefixEnd: prefixEnd)
            }
            return false
        }

        // 4. Blockquotes (`> `)
        if let match = quotePrefixRegex.firstMatch(in: lineBody, range: fullLineBodyRange) {
            let wsEnd = match.range(at: 1).length
            let prefixEnd = wsEnd + match.range(at: 2).length
            if caretOffset > wsEnd && caretOffset <= prefixEnd {
                return deletePrefix(wsEnd: wsEnd, prefixEnd: prefixEnd)
            }
            return false
        }

        // 5. ATX Headings (`# ` .. `###### `)
        if let match = headingPrefixRegex.firstMatch(in: lineBody, range: fullLineBodyRange) {
            let wsEnd = match.range(at: 1).length
            let prefixEnd = wsEnd + match.range(at: 2).length
            if caretOffset == prefixEnd {
                return deletePrefix(wsEnd: wsEnd, prefixEnd: prefixEnd)
            }
            return false
        }

        // 6. Standalone horizontal rule (`---`)
        if horizontalRuleRegex.firstMatch(in: lineBody, range: fullLineBodyRange) != nil,
           caretOffset == lineBodyLength {
            return deletePrefix(wsEnd: 0, prefixEnd: lineBodyLength)
        }

        return false
    }
}

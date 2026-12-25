import AppKit
import CoreGraphics
import Foundation
import SwiftUI

enum PaperStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case receipt
    case warm
    case ink

    var id: String { rawValue }

    var swatchColor: Color {
        switch self {
        case .receipt: return Color(hex: 0xFDFCF8)
        case .warm: return Color(hex: 0xECD9AE)
        case .ink: return Color(hex: 0x3A3632)
        }
    }

    var paperBackground: Color {
        switch self {
        case .receipt: return Color(hex: 0xFDFCF8)
        case .warm: return Color(hex: 0xF7EFDC)
        case .ink: return Color(hex: 0x23211E)
        }
    }

    var paperBackgroundNSColor: NSColor {
        switch self {
        case .receipt: return NSColor(hex: 0xFDFCF8)
        case .warm: return NSColor(hex: 0xF7EFDC)
        case .ink: return NSColor(hex: 0x23211E)
        }
    }

    var textColor: Color {
        switch self {
        case .receipt, .warm: return Color(hex: 0x26231F)
        case .ink: return Color(hex: 0xF1E9DA)
        }
    }

    var mutedTextColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F).opacity(0.68)
        case .warm: return Color(hex: 0x26231F).opacity(0.60)
        case .ink: return Color(hex: 0xF1E9DA).opacity(0.62)
        }
    }

    var dividerColor: Color {
        switch self {
        case .receipt: return Color(hex: 0xA9A49A)
        case .warm: return Color(hex: 0xD8CCB5)
        case .ink: return Color(hex: 0xF1E9DA).opacity(0.20)
        }
    }

    var accentColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F)
        case .warm: return Color(hex: 0xBD8B41)
        case .ink: return Color(hex: 0xD9A557)
        }
    }

    var linkColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x3A5878)
        case .warm: return Color(hex: 0x8F550E)
        case .ink: return Color(hex: 0xE5B060)
        }
    }

    var checkboxBorderColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F)
        case .warm: return Color(hex: 0xB3A996)
        case .ink: return Color(hex: 0x8C8375)
        }
    }

    var checkboxFillColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F)
        case .warm: return Color(hex: 0xBD8B41)
        case .ink: return Color(hex: 0xD9A557)
        }
    }

    var checkboxCheckmarkColor: Color {
        switch self {
        case .receipt, .warm: return .white
        case .ink: return Color(hex: 0x23211E)
        }
    }

    var codeBackgroundColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F).opacity(0.065)
        case .warm: return Color(hex: 0x26231F).opacity(0.075)
        case .ink: return Color(hex: 0xF1E9DA).opacity(0.10)
        }
    }

    var highlightBackgroundColor: Color {
        switch self {
        case .receipt: return Color(hex: 0xE8D49E).opacity(0.55)
        case .warm: return Color(hex: 0xE6C67A).opacity(0.55)
        case .ink: return Color(hex: 0xD9A557).opacity(0.28)
        }
    }

    var quoteBackgroundColor: Color {
        switch self {
        case .receipt: return Color(hex: 0x26231F).opacity(0.04)
        case .warm: return Color(hex: 0xBD8B41).opacity(0.08)
        case .ink: return Color(hex: 0xD9A557).opacity(0.10)
        }
    }

    var hasZigzagEdges: Bool {
        self == .receipt
    }

    var cornerRadius: CGFloat {
        self == .receipt ? 0 : 5
    }

    var footerOpacity: Double {
        self == .receipt ? 0.75 : 0.55
    }

    /// Opaque matte backdrop used ONLY for exported/copied PNG images so that
    /// pasting into WeChat or JPEG-converting apps never renders transparent edges as black.
    var exportBackdropNSColor: NSColor {
        switch self {
        case .receipt: return NSColor(hex: 0xEBE7DF)
        case .warm: return NSColor(hex: 0xE8E2D6)
        case .ink: return NSColor(hex: 0xE6E2D9)
        }
    }

    var exportBackdropColor: Color {
        switch self {
        case .receipt: return Color(hex: 0xEBE7DF)
        case .warm: return Color(hex: 0xE8E2D6)
        case .ink: return Color(hex: 0xE6E2D9)
        }
    }
}

// MARK: - Paper Markdown AST & Parser

struct PaperImageReference: Equatable, Hashable, Sendable {
    let displayName: String
    let assetID: String?
    let filePath: String?

    /// Typed lookup key separating asset ID, markdown file path, and bare Obsidian embed name
    /// so `![[a.png]]` and `![](a.png)` never collide.
    var lookupKey: String {
        if let assetID, !assetID.isEmpty { return "id:\(assetID)" }
        if let filePath, !filePath.isEmpty { return "path:\(filePath)" }
        return "embed:\(displayName)"
    }

    /// Untyped legacy key format used by earlier `pinned-papers.json` archives.
    var legacyLookupKey: String {
        if let assetID, !assetID.isEmpty { return assetID }
        if let filePath, !filePath.isEmpty { return filePath }
        return displayName
    }
}

enum PaperInlineRun: Equatable, Sendable {
    case text(String)
    case bold(String)
    case italic(String)
    case boldItalic(String)
    case strikethrough(String)
    case highlight(String)
    case code(String)
    case link(label: String, destination: String)
}

enum PaperBlock: Equatable, Sendable {
    case heading(level: Int, runs: [PaperInlineRun])
    case paragraph(runs: [PaperInlineRun])
    case todo(checked: Bool, indent: Int, runs: [PaperInlineRun])
    case bullet(indent: Int, runs: [PaperInlineRun])
    case numbered(marker: String, indent: Int, runs: [PaperInlineRun])
    case quote(runs: [PaperInlineRun])
    case codeBlock(language: String?, code: String)
    case horizontalRule
    case image(PaperImageReference)
}

enum PaperMarkdownParser {
    private static let headingRegex = try! NSRegularExpression(pattern: #"^\s*(#{1,6})\s+(.*)$"#)
    private static let todoRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(?:[-*+•]|\d+\.)\s+\[([ xX])\]\s*(.*)$"#)
    private static let bulletRegex = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+•]\s+(.*)$"#)
    private static let numberedRegex = try! NSRegularExpression(pattern: #"^([ \t]*)(\d+\.)\s+(.*)$"#)
    private static let quoteRegex = try! NSRegularExpression(pattern: #"^\s*>\s?(.*)$"#)
    private static let hrRegex = try! NSRegularExpression(pattern: #"^\s*(?:---+|\*\*\*+|___+)\s*$"#)
    private static let obsidianImageRegex = try! NSRegularExpression(pattern: #"!\[\[([^\]\r\n]+)\]\]"#)
    private static let markdownImageRegex = try! NSRegularExpression(pattern: #"!\[([^\]\r\n]*)\]\(([^\)\r\n]+)\)"#)
    private static let inlineRegex = try! NSRegularExpression(
        pattern: #"`([^`\n]+)`|\[([^\]\n]+)\]\(([^\)\n]+)\)|\[\[([^\]\n]+)\]\]|\*\*\*([^\*\n]+)\*\*\*|___([^_\n]+)___|\*\*([^\*\n]+)\*\*|__([^_\n]+)__|~~([^~\n]+)~~|==([^=\n]+)==|\*([^\*\n]+)\*|_([^_\n]+)_|(https?://[^\s<>)\]]+)"#
    )

    static func parseBlocks(_ markdown: String) -> [PaperBlock] {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [PaperBlock] = []
        var index = 0

        while index < lines.count {
            let rawLine = lines[index]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(.codeBlock(
                    language: lang.isEmpty ? nil : lang,
                    code: codeLines.joined(separator: "\n")
                ))
                continue
            }

            // Horizontal rule
            if matches(hrRegex, in: rawLine) != nil {
                blocks.append(.horizontalRule)
                index += 1
                continue
            }

            // Standalone or embedded images on a line
            if let imageBlocks = parseLineWithImages(rawLine) {
                blocks.append(contentsOf: imageBlocks)
                index += 1
                continue
            }

            // Heading
            if let match = matches(headingRegex, in: rawLine) {
                let nsLine = rawLine as NSString
                let level = min(max(match.range(at: 1).length, 1), 6)
                let content = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(level: level, runs: parseInline(content)))
                index += 1
                continue
            }

            // Todo item (must come before bullet/numbered)
            if let match = matches(todoRegex, in: rawLine) {
                let nsLine = rawLine as NSString
                let indent = indentLevel(for: nsLine.substring(with: match.range(at: 1)))
                let mark = nsLine.substring(with: match.range(at: 2))
                let content = nsLine.substring(with: match.range(at: 3))
                blocks.append(.todo(checked: mark.lowercased() == "x", indent: indent, runs: parseInline(content)))
                index += 1
                continue
            }

            // Unordered list
            if let match = matches(bulletRegex, in: rawLine) {
                let nsLine = rawLine as NSString
                let indent = indentLevel(for: nsLine.substring(with: match.range(at: 1)))
                let content = nsLine.substring(with: match.range(at: 2))
                blocks.append(.bullet(indent: indent, runs: parseInline(content)))
                index += 1
                continue
            }

            // Ordered list
            if let match = matches(numberedRegex, in: rawLine) {
                let nsLine = rawLine as NSString
                let indent = indentLevel(for: nsLine.substring(with: match.range(at: 1)))
                let marker = nsLine.substring(with: match.range(at: 2))
                let content = nsLine.substring(with: match.range(at: 3))
                blocks.append(.numbered(marker: marker, indent: indent, runs: parseInline(content)))
                index += 1
                continue
            }

            // Blockquote (coalesce consecutive quote lines)
            if matches(quoteRegex, in: rawLine) != nil {
                var quoteLines: [String] = []
                while index < lines.count, let match = matches(quoteRegex, in: lines[index]) {
                    let ns = lines[index] as NSString
                    quoteLines.append(ns.substring(with: match.range(at: 1)))
                    index += 1
                }
                blocks.append(.quote(runs: parseInline(quoteLines.joined(separator: "\n"))))
                continue
            }

            // Paragraph line
            blocks.append(.paragraph(runs: parseInline(rawLine)))
            index += 1
        }

        return blocks
    }

    static func extractImageReferences(from markdown: String) -> [PaperImageReference] {
        parseBlocks(markdown).compactMap { block in
            if case let .image(ref) = block {
                return ref
            }
            return nil
        }
    }

    static func parseInline(_ text: String) -> [PaperInlineRun] {
        guard !text.isEmpty else { return [] }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let allMatches = inlineRegex.matches(in: text, options: [], range: fullRange)
        guard !allMatches.isEmpty else { return [.text(text)] }

        var runs: [PaperInlineRun] = []
        var cursor = 0

        for match in allMatches {
            let range = match.range
            if range.location > cursor {
                let plain = nsText.substring(with: NSRange(location: cursor, length: range.location - cursor))
                if !plain.isEmpty { runs.append(.text(plain)) }
            }

            if match.range(at: 1).location != NSNotFound {
                runs.append(.code(nsText.substring(with: match.range(at: 1))))
            } else if match.range(at: 2).location != NSNotFound && match.range(at: 3).location != NSNotFound {
                let label = nsText.substring(with: match.range(at: 2))
                let dest = nsText.substring(with: match.range(at: 3))
                runs.append(.link(label: label, destination: dest))
            } else if match.range(at: 4).location != NSNotFound {
                let raw = nsText.substring(with: match.range(at: 4))
                let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
                let label = parts.first ?? raw
                runs.append(.link(label: label, destination: raw))
            } else if match.range(at: 5).location != NSNotFound {
                runs.append(.boldItalic(nsText.substring(with: match.range(at: 5))))
            } else if match.range(at: 6).location != NSNotFound {
                runs.append(.boldItalic(nsText.substring(with: match.range(at: 6))))
            } else if match.range(at: 7).location != NSNotFound {
                runs.append(.bold(nsText.substring(with: match.range(at: 7))))
            } else if match.range(at: 8).location != NSNotFound {
                runs.append(.bold(nsText.substring(with: match.range(at: 8))))
            } else if match.range(at: 9).location != NSNotFound {
                runs.append(.strikethrough(nsText.substring(with: match.range(at: 9))))
            } else if match.range(at: 10).location != NSNotFound {
                runs.append(.highlight(nsText.substring(with: match.range(at: 10))))
            } else if match.range(at: 11).location != NSNotFound {
                runs.append(.italic(nsText.substring(with: match.range(at: 11))))
            } else if match.range(at: 12).location != NSNotFound {
                runs.append(.italic(nsText.substring(with: match.range(at: 12))))
            } else if match.range(at: 13).location != NSNotFound {
                let url = nsText.substring(with: match.range(at: 13))
                runs.append(.link(label: url, destination: url))
            }

            cursor = NSMaxRange(range)
        }

        if cursor < nsText.length {
            let tail = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
            if !tail.isEmpty { runs.append(.text(tail)) }
        }

        return runs
    }

    private static func parseLineWithImages(_ line: String) -> [PaperBlock]? {
        let nsLine = line as NSString
        let fullRange = NSRange(location: 0, length: nsLine.length)

        struct FoundImage {
            let range: NSRange
            let ref: PaperImageReference
        }

        var found: [FoundImage] = []
        for match in obsidianImageRegex.matches(in: line, options: [], range: fullRange) {
            let inner = nsLine.substring(with: match.range(at: 1))
            let parts = inner.split(separator: "|", maxSplits: 1).map(String.init)
            let name = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "image"
            let id = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : nil
            found.append(FoundImage(
                range: match.range(at: 0),
                ref: PaperImageReference(
                    displayName: name.isEmpty ? "image" : name,
                    assetID: (id?.isEmpty == false) ? id : nil,
                    filePath: nil
                )
            ))
        }
        for match in markdownImageRegex.matches(in: line, options: [], range: fullRange) {
            let full = match.range(at: 0)
            if found.contains(where: { NSIntersectionRange($0.range, full).length > 0 }) { continue }
            let alt = nsLine.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let path = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(FoundImage(
                range: full,
                ref: PaperImageReference(
                    displayName: alt.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : alt,
                    assetID: nil,
                    filePath: path
                )
            ))
        }

        guard !found.isEmpty else { return nil }
        found.sort { $0.range.location < $1.range.location }

        var result: [PaperBlock] = []
        var cursor = 0
        for item in found {
            if item.range.location > cursor {
                let prefix = nsLine.substring(with: NSRange(location: cursor, length: item.range.location - cursor))
                    .trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    result.append(.paragraph(runs: parseInline(prefix)))
                }
            }
            result.append(.image(item.ref))
            cursor = NSMaxRange(item.range)
        }
        if cursor < nsLine.length {
            let suffix = nsLine.substring(with: NSRange(location: cursor, length: nsLine.length - cursor))
                .trimmingCharacters(in: .whitespaces)
            if !suffix.isEmpty {
                result.append(.paragraph(runs: parseInline(suffix)))
            }
        }
        return result
    }

    private static func matches(_ regex: NSRegularExpression, in string: String) -> NSTextCheckingResult? {
        let ns = string as NSString
        return regex.firstMatch(in: string, options: [], range: NSRange(location: 0, length: ns.length))
    }

    private static func indentLevel(for leadingWhitespace: String) -> Int {
        var spaces = 0
        for ch in leadingWhitespace {
            spaces += (ch == "\t") ? 2 : 1
        }
        return min(spaces / 2, 4)
    }
}

// MARK: - Frozen Snapshot

struct PaperSnapshot: Sendable {
    let markdown: String
    let createdAt: Date
    let style: PaperStyle
    /// Editor font style frozen at print time. `nil` is reserved for legacy pinned papers
    /// archived before font-following was introduced so they retain their original appearance.
    let fontStyle: EditorFontStyle?
    let blocks: [PaperBlock]

    init(
        markdown: String,
        createdAt: Date = Date(),
        style: PaperStyle,
        fontStyle: EditorFontStyle? = .handwritten
    ) {
        self.markdown = markdown
        self.createdAt = createdAt
        self.style = style
        self.fontStyle = fontStyle
        self.blocks = PaperMarkdownParser.parseBlocks(markdown)
    }

    func withStyle(_ nextStyle: PaperStyle) -> PaperSnapshot {
        PaperSnapshot(markdown: markdown, createdAt: createdAt, style: nextStyle, fontStyle: fontStyle)
    }

    var formattedDate: String {
        Self.dateFormatter.string(from: createdAt)
    }

    var formattedTime: String {
        Self.timeFormatter.string(from: createdAt)
    }

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy.MM.dd"
        return df
    }()

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm"
        return df
    }()
}

// MARK: - Deterministic Print Feed Motion

enum PrintFeedPhase: Equatable, Sendable {
    case idle
    case feeding
    case pauseBeforeTear
    case tearing
    case settled
}

/// Deterministic thermal-printer paper feed & tear-off motion model matching the prototype:
/// - Default line-by-line cadence over 2.5s (68% ease-out step + 32% micro-pause per line)
/// - 0.18s pause before tearing off
/// - 0.55s spring settle dropping `tearDropY` (34pt) and tilting `-1.6°`
/// - Under Reduce Motion, skips feed and fades directly into the settled pose.
struct PrintFeedMotion: Equatable, Sendable {
    static let feedDuration: TimeInterval = 2.5
    static let minAdaptiveFeedDuration: TimeInterval = 1.15
    static let maxAdaptiveFeedDuration: TimeInterval = 2.15
    static let pauseBeforeTearDuration: TimeInterval = 0.18
    static let tearDuration: TimeInterval = 0.55
    static let settledDropY: CGFloat = 34
    static let settledRotationDegrees: CGFloat = -1.6
    static let linePitch: CGFloat = 27
    static let maxStepDt: TimeInterval = 1.0 / 30.0

    let paperHeight: CGFloat
    let reduceMotion: Bool
    let stepCount: Int
    let effectiveFeedDuration: TimeInterval

    private(set) var phase: PrintFeedPhase = .idle
    private(set) var elapsedInPhase: TimeInterval = 0

    /// Fraction of the paper currently emerged from the slot: `0` = hidden inside slot, `1` = fully fed.
    private(set) var feedProgress: CGFloat = 0
    /// Extra downward drop after tear-off: `0` -> `settledDropY`.
    private(set) var tearDropY: CGFloat = 0
    /// Tilt angle in degrees after tear-off: `0` -> `settledRotationDegrees`.
    private(set) var rotationDegrees: CGFloat = 0
    /// Overall opacity (used when `reduceMotion == true`).
    private(set) var opacity: CGFloat = 1

    init(paperHeight: CGFloat, reduceMotion: Bool = false, adaptiveDuration: Bool = false) {
        self.paperHeight = max(paperHeight, 80)
        self.reduceMotion = reduceMotion
        let rawSteps = Int(((self.paperHeight + 6) / Self.linePitch).rounded())
        self.stepCount = min(max(rawSteps, 6), 18)
        if adaptiveDuration {
            let normalized = min(max((self.paperHeight - 120) / 320, 0), 1)
            self.effectiveFeedDuration = Self.minAdaptiveFeedDuration
                + (Self.maxAdaptiveFeedDuration - Self.minAdaptiveFeedDuration) * TimeInterval(normalized)
        } else {
            self.effectiveFeedDuration = Self.feedDuration
        }
    }

    var isClippingTopEdge: Bool {
        phase == .feeding || phase == .pauseBeforeTear
    }

    var isSlotExpanded: Bool {
        phase == .feeding || phase == .pauseBeforeTear
    }

    var isActionBarVisible: Bool {
        phase == .settled
    }

    /// Vertical translation applied to the paper layer in flipped (downward-positive) coordinates:
    /// Starts at `-(paperHeight + 6)` hidden above the clip mouth, advances to `0`, then drops to `+settledDropY`.
    var paperTranslationY: CGFloat {
        let hiddenHeight = paperHeight + 6
        return -hiddenHeight * (1 - feedProgress) + tearDropY
    }

    mutating func start() {
        elapsedInPhase = 0
        if reduceMotion {
            phase = .settled
            feedProgress = 1
            tearDropY = Self.settledDropY
            rotationDegrees = Self.settledRotationDegrees
            opacity = 1
        } else {
            phase = .feeding
            feedProgress = 0
            tearDropY = 0
            rotationDegrees = 0
            opacity = 1
        }
    }

    mutating func snapSettled() {
        phase = .settled
        elapsedInPhase = 0
        feedProgress = 1
        tearDropY = Self.settledDropY
        rotationDegrees = Self.settledRotationDegrees
        opacity = 1
    }

    /// Immediately completes feed / pre-tear pause and jumps into `.tearing` so
    /// Space or clicking the paper skips waiting while keeping the tear-off settle.
    @discardableResult
    mutating func fastForwardToTear() -> Bool {
        guard phase == .feeding || phase == .pauseBeforeTear else { return false }
        feedProgress = 1
        phase = .tearing
        elapsedInPhase = 0
        return true
    }

    /// Advances the animation by `rawDt` seconds. Returns `true` when it reaches `.settled`.
    @discardableResult
    mutating func step(dt rawDt: TimeInterval) -> Bool {
        guard phase != .idle && phase != .settled else { return phase == .settled }
        let dt = min(max(rawDt, 0), Self.maxStepDt)
        guard dt > 0 else { return false }

        elapsedInPhase += dt

        switch phase {
        case .feeding:
            let t = min(elapsedInPhase / max(effectiveFeedDuration, 0.01), 1.0)
            feedProgress = Self.lineByLineProgress(normalizedTime: t, steps: stepCount)
            tearDropY = 0
            rotationDegrees = 0
            if t >= 1.0 {
                feedProgress = 1
                phase = .pauseBeforeTear
                elapsedInPhase = 0
            }
            return false

        case .pauseBeforeTear:
            feedProgress = 1
            if elapsedInPhase >= Self.pauseBeforeTearDuration {
                phase = .tearing
                elapsedInPhase = 0
            }
            return false

        case .tearing:
            let t = min(elapsedInPhase / Self.tearDuration, 1.0)
            let eased = Self.overshootEaseOut(t)
            feedProgress = 1
            tearDropY = Self.settledDropY * eased
            rotationDegrees = Self.settledRotationDegrees * eased
            if t >= 1.0 {
                snapSettled()
                return true
            }
            return false

        case .idle, .settled:
            return phase == .settled
        }
    }

    /// Matches the HTML prototype's line-by-line keyframe cadence:
    /// For each step `i`, the first 68% advances 88% of a step with ease-out,
    /// and the remaining 32% crawls linearly through the last 12%.
    static func lineByLineProgress(normalizedTime t: Double, steps: Int) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        if clamped <= 0 { return 0 }
        if clamped >= 1 { return 1 }

        let n = Double(max(steps, 1))
        let scaled = clamped * n
        let stepIndex = min(floor(scaled), n - 1)
        let local = scaled - stepIndex
        let base = stepIndex / n
        let stepSpan = 1.0 / n

        let withinStep: Double
        if local < 0.68 {
            let u = local / 0.68
            // Smooth cubic ease-out approximating cubic-bezier(0.4, 0, 0.3, 1)
            let eased = u < 0.5
                ? 2 * u * u
                : 1 - pow(-2 * u + 2, 2) / 2
            withinStep = eased * 0.88
        } else {
            let u = (local - 0.68) / 0.32
            withinStep = 0.88 + u * 0.12
        }

        return CGFloat(min(max(base + withinStep * stepSpan, 0), 1))
    }

    /// Gentle spring-like overshoot curve approximating cubic-bezier(0.25, 1.2, 0.4, 1).
    private static func overshootEaseOut(_ t: Double) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        let c1 = 1.18
        let c3 = c1 + 1.0
        let x = clamped - 1.0
        return CGFloat(1.0 + c3 * x * x * x + c1 * x * x)
    }
}

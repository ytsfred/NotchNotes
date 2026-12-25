import AppKit
import Foundation
import MarkdownEngine

/// Lightweight, zero-dependency syntax highlighter tuned for the Warm Ink and paper themes.
/// Avoids SwiftPM resource-bundle lookup failures inside standalone `.app` packages.
final class ObsidianSyntaxHighlighter: SyntaxHighlighter, @unchecked Sendable {
    // Instances live with the other theme colors in NotchTheme.swift.

    private let codeBackground: NSColor
    private let baseTextColor: NSColor
    private let keywordColor: NSColor
    private let functionColor: NSColor
    private let stringColor: NSColor
    private let numberColor: NSColor
    private let typeColor: NSColor
    private let commentColor: NSColor

    private let cache = NSCache<NSString, NSAttributedString>()
    private static let fontCacheLock = NSLock()
    nonisolated(unsafe) private static var fontCache: [Int: NSFont] = [:]

    private static let keywordRegex = try! NSRegularExpression(
        pattern: #"\b(func|let|var|struct|class|enum|protocol|extension|import|return|if|else|guard|switch|case|default|for|while|in|break|continue|throw|throws|try|catch|async|await|public|private|internal|fileprivate|static|final|override|init|self|Self|true|false|nil|null|undefined|const|function|export|from|type|interface|def|class|pass|lambda|with|as|yield|None|True|False|fn|pub|mut|impl|match|use|mod|select|SELECT|FROM|WHERE|INSERT|UPDATE|DELETE|JOIN|ORDER|GROUP|BY|LIMIT|echo|export|fi|then|done|do)\b"#
    )
    private static let callRegex = try! NSRegularExpression(
        pattern: #"\b([a-zA-Z_][a-zA-Z0-9_]*)(?=\s*\()"#
    )
    private static let typeRegex = try! NSRegularExpression(
        pattern: #"\b([A-Z][A-Za-z0-9_]*)\b"#
    )
    private static let numberRegex = try! NSRegularExpression(
        pattern: #"\b(0x[0-9a-fA-F]+|\d+(?:\.\d+)?)\b"#
    )
    private static let stringRegex = try! NSRegularExpression(
        pattern: #"("(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')"#
    )
    private static let commentRegex = try! NSRegularExpression(
        pattern: #"(//[^\n]*|#[^\n]*|/\*[\s\S]*?\*/)"#
    )

    init(
        codeBackground: NSColor,
        baseTextColor: NSColor,
        keywordColor: NSColor,
        functionColor: NSColor,
        stringColor: NSColor,
        numberColor: NSColor,
        typeColor: NSColor,
        commentColor: NSColor
    ) {
        self.codeBackground = codeBackground
        self.baseTextColor = baseTextColor
        self.keywordColor = keywordColor
        self.functionColor = functionColor
        self.stringColor = stringColor
        self.numberColor = numberColor
        self.typeColor = typeColor
        self.commentColor = commentColor
        cache.countLimit = 128
    }

    /// Token colors, for contrast checks.
    var tokenColors: [(String, NSColor)] {
        [("base", baseTextColor), ("keyword", keywordColor), ("function", functionColor),
         ("string", stringColor), ("number", numberColor), ("type", typeColor), ("comment", commentColor)]
    }

    var appearanceDidChangeNotification: Notification.Name? { nil }

    func codeFont(size: CGFloat) -> NSFont {
        let key = Int((size * 10).rounded())
        Self.fontCacheLock.lock()
        if let cached = Self.fontCache[key] {
            Self.fontCacheLock.unlock()
            return cached
        }
        Self.fontCacheLock.unlock()

        let resolved = NSFont(name: "SF Mono", size: size)
            ?? NSFont(name: "Menlo", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)

        Self.fontCacheLock.lock()
        Self.fontCache[key] = resolved
        Self.fontCacheLock.unlock()
        return resolved
    }

    func backgroundColor() -> NSColor {
        codeBackground
    }

    func highlight(code: String, language: String?) -> NSAttributedString? {
        let key = "\(language ?? "")::\(code)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let nsCode = code as NSString
        let fullRange = NSRange(location: 0, length: nsCode.length)
        let attributed = NSMutableAttributedString(
            string: code,
            attributes: [.foregroundColor: baseTextColor]
        )

        apply(Self.typeRegex, color: typeColor, to: attributed, in: code, range: fullRange)
        apply(Self.callRegex, color: functionColor, to: attributed, in: code, range: fullRange)
        apply(Self.keywordRegex, color: keywordColor, to: attributed, in: code, range: fullRange)
        apply(Self.numberRegex, color: numberColor, to: attributed, in: code, range: fullRange)
        apply(Self.stringRegex, color: stringColor, to: attributed, in: code, range: fullRange)
        apply(Self.commentRegex, color: commentColor, to: attributed, in: code, range: fullRange)

        cache.setObject(attributed, forKey: key)
        return attributed
    }

    private func apply(
        _ regex: NSRegularExpression,
        color: NSColor,
        to attributed: NSMutableAttributedString,
        in source: String,
        range: NSRange
    ) {
        for match in regex.matches(in: source, options: [], range: range) {
            let targetRange = match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound
                ? match.range(at: 1)
                : match.range
            attributed.addAttribute(.foregroundColor, value: color, range: targetRange)
        }
    }
}

import AppKit
import MarkdownEngine
import SwiftUI

enum EditorFontStyle: String, CaseIterable, Identifiable, Sendable {
    case handwritten
    case system

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .handwritten:
            return "pencil.and.outline"
        case .system:
            return "textformat"
        }
    }
}

struct ResolvedEditorFont: Equatable {
    let style: EditorFontStyle
    let fontName: String
    let boldFontName: String?
    let fontSize: CGFloat
    let isHandwrittenActive: Bool

    var regularNSFont: NSFont {
        if isHandwrittenActive, let custom = NSFont(name: fontName, size: fontSize) {
            return custom
        }
        return NSFont.systemFont(ofSize: fontSize)
    }

    func swiftUIFont(size: CGFloat? = nil, bold: Bool = false) -> Font {
        let targetSize = size ?? fontSize
        if isHandwrittenActive {
            let name = bold ? (boldFontName ?? fontName) : fontName
            return .custom(name, size: targetSize)
        }
        return .system(size: targetSize, weight: bold ? .semibold : .regular)
    }
}

enum EditorFontResolver {
    static let handwrittenRegularNames = ["HannotateSC-W5", "Hannotate SC"]
    static let handwrittenBoldNames = ["HannotateSC-W7", "HannotateSC-W5"]
    static let handwrittenBodySize: CGFloat = NoteMetrics.body + 1.0 // 15pt (1pt larger than 14pt system body)
    static let systemBodySize: CGFloat = NoteMetrics.body            // 14pt
    static let goalTitleSize: CGFloat = 20.0
    static let synthesizedItalicObliqueness: CGFloat = 0.22

    typealias FontLookup = (String, CGFloat) -> NSFont?

    static func resolve(
        style: EditorFontStyle,
        fontLookup: FontLookup = { NSFont(name: $0, size: $1) }
    ) -> ResolvedEditorFont {
        switch style {
        case .system:
            let sys = NSFont.systemFont(ofSize: systemBodySize)
            return ResolvedEditorFont(
                style: .system,
                fontName: sys.fontName,
                boldFontName: nil,
                fontSize: systemBodySize,
                isHandwrittenActive: false
            )
        case .handwritten:
            for candidate in handwrittenRegularNames {
                if let regular = fontLookup(candidate, handwrittenBodySize) {
                    let boldName = handwrittenBoldNames.first { fontLookup($0, handwrittenBodySize) != nil }
                    return ResolvedEditorFont(
                        style: .handwritten,
                        fontName: regular.fontName,
                        boldFontName: boldName,
                        fontSize: handwrittenBodySize,
                        isHandwrittenActive: true
                    )
                }
            }
            // Fallback cleanly to system font when Hannotate SC is not installed/downloaded.
            let sys = NSFont.systemFont(ofSize: systemBodySize)
            return ResolvedEditorFont(
                style: .handwritten,
                fontName: sys.fontName,
                boldFontName: nil,
                fontSize: systemBodySize,
                isHandwrittenActive: false
            )
        }
    }

    /// Resolves the Goal page's large headline font (always Hannotate SC when available,
    /// gracefully falling back to system font when unavailable).
    static func resolveGoalTitleNSFont(
        size: CGFloat = goalTitleSize,
        fontLookup: FontLookup = { NSFont(name: $0, size: $1) }
    ) -> NSFont {
        for candidate in handwrittenRegularNames {
            if let font = fontLookup(candidate, size) {
                return font
            }
        }
        return NSFont.systemFont(ofSize: size, weight: .medium)
    }

    static func resolveGoalTitleSwiftUIFont(
        size: CGFloat = goalTitleSize,
        fontLookup: FontLookup = { NSFont(name: $0, size: $1) }
    ) -> Font {
        for candidate in handwrittenRegularNames {
            if let font = fontLookup(candidate, size) {
                return .custom(font.fontName, size: size)
            }
        }
        return .system(size: size, weight: .medium)
    }

    static func isHandwrittenFontAvailable(
        fontLookup: FontLookup = { NSFont(name: $0, size: $1) }
    ) -> Bool {
        handwrittenRegularNames.contains { fontLookup($0, handwrittenBodySize) != nil }
    }
}

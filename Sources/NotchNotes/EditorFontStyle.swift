import AppKit
import MarkdownEngine
import SwiftUI

enum EditorFontStyle: String, CaseIterable, Codable, Identifiable, Sendable {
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

struct ResolvedEditorFont: Equatable, Sendable {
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

    /// Resolves an `NSFont` matching the editor's typography rules:
    /// - Handwritten bold uses `boldFontName` (e.g. `HannotateSC-W7`).
    /// - Italic uses the native italic face when available (e.g. system SF Pro), and falls back to
    ///   an affine shear matrix (`0.24`) matching `MarkdownStyler` for fonts without a native italic face.
    /// - System digits can opt into tabular monospaced digits, while handwritten digits keep the handwritten face.
    func nsFont(
        size: CGFloat? = nil,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        monospacedDigits: Bool = false,
        fontLookup: EditorFontResolver.FontLookup = { NSFont(name: $0, size: $1) }
    ) -> NSFont {
        let targetSize = size ?? fontSize
        let isBoldWeight = weight == .bold || weight == .semibold || weight == .heavy || weight == .black

        var base: NSFont
        if isHandwrittenActive {
            let preferredName = isBoldWeight ? (boldFontName ?? fontName) : fontName
            if let custom = fontLookup(preferredName, targetSize) ?? fontLookup(fontName, targetSize) {
                base = custom
            } else {
                base = monospacedDigits
                    ? NSFont.monospacedDigitSystemFont(ofSize: targetSize, weight: weight)
                    : NSFont.systemFont(ofSize: targetSize, weight: weight)
            }
        } else {
            base = monospacedDigits
                ? NSFont.monospacedDigitSystemFont(ofSize: targetSize, weight: weight)
                : NSFont.systemFont(ofSize: targetSize, weight: weight)
        }

        if italic {
            let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
            if converted.fontDescriptor.symbolicTraits.contains(.italic) {
                base = converted
            } else if let descFont = NSFont(
                descriptor: base.fontDescriptor.withSymbolicTraits(isBoldWeight ? [.bold, .italic] : .italic),
                size: base.pointSize
            ), descFont.fontDescriptor.symbolicTraits.contains(.italic) {
                base = descFont
            } else {
                base = EditorFontResolver.slantedNSFont(from: base)
            }
        }

        return base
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
    static let synthesizedItalicShear: CGFloat = 0.24

    static func slantedNSFont(from font: NSFont, shear: CGFloat = synthesizedItalicShear) -> NSFont {
        let s = font.pointSize
        let transform = AffineTransform(
            m11: s,
            m12: 0,
            m21: s * shear,
            m22: s,
            tX: 0,
            tY: 0
        )
        return NSFont(descriptor: font.fontDescriptor, textTransform: transform) ?? font
    }

    typealias FontLookup = (String, CGFloat) -> NSFont?

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var defaultResolvedCache: [EditorFontStyle: ResolvedEditorFont] = [:]

    static func resolve(style: EditorFontStyle) -> ResolvedEditorFont {
        cacheLock.lock()
        if let cached = defaultResolvedCache[style] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let resolved = resolve(style: style, fontLookup: { NSFont(name: $0, size: $1) })
        cacheLock.lock()
        defaultResolvedCache[style] = resolved
        cacheLock.unlock()
        return resolved
    }

    static func resolve(
        style: EditorFontStyle,
        fontLookup: FontLookup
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

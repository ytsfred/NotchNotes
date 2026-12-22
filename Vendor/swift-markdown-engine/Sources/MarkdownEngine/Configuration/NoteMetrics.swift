import AppKit
import Foundation

/// Point sizes shared by the editor, TextKit rendering and mouse hit testing.
public enum NoteMetrics {
    public static let body: CGFloat = 14
    public static let headings: [CGFloat] = [18, 16, 15, 14, 13.5, 13]
    public static let column: CGFloat = 22
    static let line: CGFloat = 26
    static let blank: CGFloat = 18
    static let circle: CGFloat = 14
    static let stroke: CGFloat = 1.25
    static let tick: CGFloat = 1.4
    static let dot: CGFloat = 4

    /// Paragraph line height and baseline lift that vertically center glyphs inside a
    /// fixed `targetHeight` TextKit 2 line box without shrinking `layoutFragmentFrame.height`.
    /// TextKit 2 trims the rounded font descent once `baselineOffset` lifts glyphs clear of it,
    /// so compensating both `minimumLineHeight` and `baselineOffset` by that descent keeps the
    /// rendered line height equal to `targetHeight`.
    static func lineMetrics(
        forTargetHeight targetHeight: CGFloat,
        font: NSFont
    ) -> (paragraphLineHeight: CGFloat, baselineOffset: CGFloat) {
        let natural = font.ascender - font.descender
        let lift = max(0, ((targetHeight - natural) / 2).rounded(.toNearestOrAwayFromZero))
        guard lift > 0 else { return (targetHeight, 0) }
        let descenderPad = abs(font.descender).rounded(.toNearestOrAwayFromZero)
        return (targetHeight + descenderPad, lift + descenderPad)
    }

    static let bodyLineMetrics: (paragraphLineHeight: CGFloat, baselineOffset: CGFloat) = lineMetrics(
        forTargetHeight: line,
        font: NSFont.systemFont(ofSize: body)
    )
    static let paragraphLineHeight: CGFloat = bodyLineMetrics.paragraphLineHeight
    static let lineBaselineOffset: CGFloat = bodyLineMetrics.baselineOffset
}

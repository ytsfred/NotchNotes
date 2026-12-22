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
}

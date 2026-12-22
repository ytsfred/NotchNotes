import AppKit
import Foundation

/// Point sizes shared by the editor, TextKit rendering and mouse hit testing.
public enum NoteMetrics {
    public static let body: CGFloat = 14
    public static let headings: [CGFloat] = [18, 16, 15, 14, 13.5, 13]
    public static let column: CGFloat = 22
    /// Natural 14pt line box height (hugs SF Pro, PingFang SC, and IME underline cleanly
    /// so the caret stays compact at 19pt without any baselineOffset hack).
    static let line: CGFloat = 19
    /// Extra vertical leading between wrapped lines in a paragraph (wrap pitch = 22pt).
    static let lineSpacing: CGFloat = 3
    /// Extra vertical spacing after each non-blank paragraph (list/body pitch = 25pt).
    static let paragraphSpacing: CGFloat = 3
    /// Blank line height matches `line` so the caret height never jumps on empty lines.
    static let blank: CGFloat = 19
    static let circle: CGFloat = 14
    static let stroke: CGFloat = 1.25
    static let tick: CGFloat = 1.4
    static let dot: CGFloat = 4
}

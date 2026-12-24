import AppKit
import MarkdownEngine
import SwiftUI

// MARK: - Setting and resolved theme

/// The "Appearance" setting.
enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

/// The theme actually drawn. Every color lives in `palette`, `editorTheme`
/// and `syntaxHighlighter` below; views read them and never branch on the theme.
enum NotchTheme: String, Sendable {
    case light
    case dark

    static func resolve(mode: AppearanceMode, systemIsDark: Bool) -> NotchTheme {
        switch mode {
        case .system: return systemIsDark ? .dark : .light
        case .light: return .light
        case .dark: return .dark
        }
    }

    var colorScheme: ColorScheme { self == .dark ? .dark : .light }

    /// Panel appearance, so AppKit menus, alerts and scrollers match.
    var appearanceName: NSAppearance.Name { self == .dark ? .darkAqua : .aqua }

    var palette: NotchVisualPalette { self == .dark ? .dark : .light }

    var editorTheme: MarkdownEditorTheme { self == .dark ? Self.darkEditorTheme : Self.lightEditorTheme }

    var syntaxHighlighter: ObsidianSyntaxHighlighter {
        self == .dark ? ObsidianSyntaxHighlighter.warmInk : ObsidianSyntaxHighlighter.paperInk
    }

    /// Text selection fill. `nil` keeps the system selection color (the dark look so far).
    var editorSelectionBackground: NSColor? {
        self == .dark ? nil : PaperInk.selection
    }

}

// MARK: - Palette

/// Panel colors. The dark values are the original Warm Ink look, unchanged;
/// the light values fill the paper sheet seamlessly to the top edge.
struct NotchVisualPalette: Sendable {
    /// Top-edge black used to blend into the physical notch on dark theme; nil on light paper.
    let notchBlack: Color?
    let surfaceTop: Color
    let surfaceBottom: Color
    let floatingTop: Color
    let floatingBottom: Color
    let footerSurface: Color
    let dividerColor: Color

    /// Accent fills (pressed capsule, dock-target rims, tints).
    let accent: Color
    /// Accent used for text and icons.
    let accentText: Color

    /// Base for translucent fills and hairlines (white on dark, ink on paper).
    let ink: Color
    let rimTint: Color
    private let floatingRim: [Color]
    private let dockedRim: [Color]
    /// Text/icon colors used by `foreground(_:)` on paper; nil on dark.
    private let solidForeground: (strong: Color, medium: Color, faint: Color)?

    let placeholderText: Color
    let characterCountText: Color
    let focusConfirmText: Color

    let popoverFill: Color
    let popoverStroke: Color
    let popoverShadow: Color
    let listText: Color
    let listIcon: Color
    let listSecondaryText: Color
    /// Extra fade on `listSecondaryText` (the ⌘ shortcuts).
    let listSecondaryOpacity: Double
    let listSelectedBackground: Color
    let listHoverBackground: Color

    let menuFill: Color
    let menuStroke: Color

    let dotFill: Color
    let dotHoverFill: Color
    let goalDotFill: Color
    let goalDotHoverFill: Color
    let capsuleFill: Color
    let dotTrackFill: Color
    let tooltipText: Color
    let tooltipFill: Color
    let tooltipStroke: Color

    let goalTitleText: Color
    let goalUnderlineStroke: Color
    let goalPlaceholderText: Color
    let goalTodoText: Color
    let goalCheckboxBorder: Color
    let goalCheckboxFill: Color
    let goalCheckboxCheckmark: Color

    let todayHeroText: Color
    let todaySecondaryText: Color
    let todayFaintText: Color
    let todayRingMuted: Color
    let todayGold: Color
    let todayPaperFill: Color
    let todayPaperInk: Color
    let todayPaperShadow: Color
    let todayCompletedCheckmark: Color

    let handleShadow: Color
    private let focusTint: Color
    private let restTint: Color
    private let pausedTint: Color
    private let snapHintBottom: Color?

    /// Text or icon that is drawn as white at `opacity` on the dark panel.
    /// On paper translucent ink is too faint for text, so it maps to a solid
    /// color: strong from 0.8 up, medium from 0.25 up, faint below (disabled).
    func foreground(_ opacity: Double) -> Color {
        guard let solid = solidForeground else { return ink.opacity(opacity) }
        if opacity >= 0.8 { return solid.strong }
        if opacity >= 0.25 { return solid.medium }
        return solid.faint
    }

    func rimColors(pinned: Bool) -> [Color] {
        pinned ? floatingRim : dockedRim
    }

    func timerTint(paused: Bool, resting: Bool) -> Color {
        if paused { return pausedTint }
        return resting ? restTint : focusTint
    }

    /// Fill of the "drop to dock back" hint under the notch. Dark on notched
    /// screens blends from notch black into the hint bottom; light (and any
    /// screen without a physical notch) fills seamlessly with the surface.
    func snapHintStops(hasPhysicalNotch: Bool = true) -> [Gradient.Stop] {
        if hasPhysicalNotch, let notchBlack, let snapHintBottom {
            return [.init(color: notchBlack, location: 0), .init(color: snapHintBottom, location: 1)]
        }
        return [.init(color: surfaceTop, location: 0), .init(color: surfaceBottom, location: 1)]
    }

    static let dark: NotchVisualPalette = {
        let accent = Color(red: 0.898, green: 0.643, blue: 0.302)       // #E5A44D
        let accentSoft = Color(red: 0.953, green: 0.769, blue: 0.490)   // #F3C47D
        let rimTint = Color(red: 1.0, green: 0.94, blue: 0.86)
        let dotInk = Color(red: 0.937, green: 0.914, blue: 0.867)       // #EFE9DD
        return NotchVisualPalette(
            notchBlack: Color(red: 0.024, green: 0.024, blue: 0.024),   // #060606
            surfaceTop: Color(red: 0.106, green: 0.098, blue: 0.086),   // #1B1916
            surfaceBottom: Color(red: 0.125, green: 0.114, blue: 0.102),// #201D1A
            floatingTop: Color(red: 0.133, green: 0.122, blue: 0.110).opacity(0.97),
            floatingBottom: Color(red: 0.114, green: 0.102, blue: 0.094).opacity(0.97),
            footerSurface: Color(red: 0.102, green: 0.094, blue: 0.086),// #1A1816
            dividerColor: rimTint.opacity(0.075),
            accent: accent,
            accentText: accentSoft,
            ink: .white,
            rimTint: rimTint,
            floatingRim: [rimTint.opacity(0.18), rimTint.opacity(0.09), rimTint.opacity(0.05)],
            dockedRim: [rimTint.opacity(0.11), rimTint.opacity(0.06), rimTint.opacity(0.05)],
            solidForeground: nil,
            placeholderText: .white.opacity(0.40),
            characterCountText: .white.opacity(0.42),
            focusConfirmText: Color(hex: 0x1A1612),
            popoverFill: Color(red: 0.19, green: 0.18, blue: 0.17),
            popoverStroke: rimTint.opacity(0.12),
            popoverShadow: .black.opacity(0.40),
            listText: rimTint.opacity(0.90),
            listIcon: rimTint.opacity(0.56),
            listSecondaryText: rimTint.opacity(0.90),
            listSecondaryOpacity: 0.58,
            listSelectedBackground: accent.opacity(0.15),
            listHoverBackground: rimTint.opacity(0.09),
            menuFill: Color(red: 0.095, green: 0.098, blue: 0.112).opacity(0.98),
            menuStroke: .white.opacity(0.10),
            dotFill: dotInk.opacity(0.28),
            dotHoverFill: dotInk.opacity(0.69),
            goalDotFill: Color(hex: 0xC4924A),
            goalDotHoverFill: Color(hex: 0xDDA95B),
            capsuleFill: Color(red: 0.937, green: 0.890, blue: 0.804),  // #EFE3CD
            dotTrackFill: dotInk.opacity(0.07),
            tooltipText: dotInk,
            tooltipFill: Color(red: 0.184, green: 0.165, blue: 0.133),  // #2F2A22
            tooltipStroke: Color(red: 0.271, green: 0.247, blue: 0.204),// #453F34
            goalTitleText: Color(hex: 0xF3ECDF),
            goalUnderlineStroke: Color(hex: 0xC4924A),
            goalPlaceholderText: Color(hex: 0x8D877B),
            goalTodoText: Color(red: 0.914, green: 0.890, blue: 0.847),
            goalCheckboxBorder: Color(hex: 0x6B665C),
            goalCheckboxFill: Color(hex: 0xC9964A),
            goalCheckboxCheckmark: Color(red: 0.102, green: 0.086, blue: 0.071),
            todayHeroText: Color(hex: 0xF5EDDD),
            todaySecondaryText: Color(hex: 0xA99F8E),
            todayFaintText: Color(hex: 0x857B6C),
            todayRingMuted: Color(hex: 0x7D7466),
            todayGold: Color(hex: 0xD9A24F),
            todayPaperFill: Color(hex: 0xF6EEDD),
            todayPaperInk: Color(hex: 0x2C2720),
            todayPaperShadow: Color.black.opacity(0.55),
            todayCompletedCheckmark: Color(hex: 0x1A1815),
            handleShadow: .black.opacity(0.32),
            focusTint: FocusTimer.focusColor,
            restTint: FocusTimer.restColor,
            pausedTint: .white.opacity(0.6),
            snapHintBottom: Color(red: 0.11, green: 0.095, blue: 0.08)
        )
    }()

    static let light: NotchVisualPalette = {
        let p = PaperInk.self
        return NotchVisualPalette(
            notchBlack: nil,
            surfaceTop: p.top,
            surfaceBottom: p.bottom,
            floatingTop: p.top,
            floatingBottom: p.bottom,
            footerSurface: p.foot,
            dividerColor: p.line,
            accent: p.fill,
            accentText: p.amber,
            ink: p.ink,
            rimTint: p.ink,
            floatingRim: [p.rim, p.rim, p.rim],
            dockedRim: [p.rim.opacity(0), p.rim.opacity(0.7), p.rim],
            solidForeground: (p.ink, p.dim, p.faint),
            placeholderText: p.dim,
            characterCountText: p.dim,
            focusConfirmText: Color(hex: 0xFFFAF0),
            popoverFill: p.pop,
            popoverStroke: p.rim,
            popoverShadow: p.shadow.opacity(0.25),
            listText: p.ink,
            listIcon: p.dim,
            listSecondaryText: p.dim,
            listSecondaryOpacity: 1,
            listSelectedBackground: p.sel,
            listHoverBackground: p.ink.opacity(0.06),
            menuFill: p.pop,
            menuStroke: p.rim,
            dotFill: p.ink.opacity(0.22),
            dotHoverFill: p.dim,
            goalDotFill: Color(hex: 0xC4924A),
            goalDotHoverFill: Color(hex: 0xB37E35),
            capsuleFill: p.cap,
            dotTrackFill: p.ink.opacity(0.06),
            tooltipText: p.ink,
            tooltipFill: p.pop,
            tooltipStroke: p.rim,
            goalTitleText: Color(hex: 0x3A3128),
            goalUnderlineStroke: Color(hex: 0xC4924A),
            goalPlaceholderText: Color(hex: 0x8B7F6C),
            goalTodoText: p.ink,
            goalCheckboxBorder: Color(hex: 0xB3A996),
            goalCheckboxFill: Color(hex: 0xBD8B41),
            goalCheckboxCheckmark: .white,
            todayHeroText: Color(hex: 0x2E2A24),
            todaySecondaryText: Color(hex: 0x71685A),
            todayFaintText: Color(hex: 0x8B8171),
            todayRingMuted: Color(hex: 0xA99D8A),
            todayGold: Color(hex: 0xB9812F),
            todayPaperFill: Color(hex: 0xFFFEFA),
            todayPaperInk: Color(hex: 0x2C2720),
            todayPaperShadow: Color(red: 80.0 / 255.0, green: 58.0 / 255.0, blue: 24.0 / 255.0, opacity: 0.38),
            todayCompletedCheckmark: Color(hex: 0xEFE8DA),
            handleShadow: p.shadow.opacity(0.22),
            focusTint: p.focus,
            restTint: p.rest,
            pausedTint: p.dim,
            snapHintBottom: nil
        )
    }()
}

/// Light-theme colors. Taken from the design page's `.p` variables; `dim` and
/// `amber` are darkened (#756C5E → #6B6256, #A5661A → #8F550E) so text reaches
/// 4.5:1 on every paper surface, including the selected row and code blocks.
enum PaperInk {
    static let top = Color(hex: 0xF9F5EC)
    static let bottom = Color(hex: 0xF4EEE2)
    static let foot = Color(hex: 0xF0E9DB)
    static let line = Color(hex: 0xE4DBCA)
    static let rim = Color(hex: 0xD8CDB9)
    static let pop = Color(hex: 0xFDFAF3)
    static let sel = Color(hex: 0xF1E0C1)
    static let code = Color(hex: 0xEBE2D1)
    static let ink = Color(hex: 0x2E2A24)
    static let cap = Color(hex: 0x3B352C)
    static let dim = Color(hex: 0x6B6256)
    static let faint = Color(hex: 0xB5AB9A)
    static let amber = Color(hex: 0x8F550E)
    static let fill = Color(hex: 0xCB8C35)
    static let shadow = Color(hex: 0x2A2216)
    static let focus = Color(hex: 0xA8392A)
    static let rest = Color(hex: 0x236B60)

    static let selection = NSColor(hex: 0xF1E0C1)
}

// MARK: - Editor colors

extension NotchTheme {
    fileprivate static let darkEditorTheme: MarkdownEditorTheme = {
        let amber = NSColor(calibratedRed: 0.898, green: 0.643, blue: 0.302, alpha: 1.0)     // #E5A44D
        let warmCoral = NSColor(calibratedRed: 0.941, green: 0.702, blue: 0.494, alpha: 1.0) // #F0B37E
        let ivory = NSColor(calibratedRed: 0.914, green: 0.890, blue: 0.847, alpha: 1.0)     // #E9E3D8
        let warmRim = NSColor(calibratedRed: 1.0, green: 0.94, blue: 0.86, alpha: 1.0)
        return MarkdownEditorTheme(
            bodyText: ivory,
            mutedText: ivory.withAlphaComponent(0.52),
            disabledText: ivory.withAlphaComponent(0.34),
            headingMarker: amber.withAlphaComponent(0.48),
            link: amber,
            incompleteLink: amber.withAlphaComponent(0.72),
            findMatchHighlight: amber.withAlphaComponent(0.35),
            findCurrentMatchHighlight: amber,
            latexLightModeText: ivory,
            latexDarkModeText: ivory,
            strikethroughColor: ivory.withAlphaComponent(0.42),
            blockquoteAccent: amber,
            blockquoteBackground: amber.withAlphaComponent(0.08),
            horizontalRuleColor: amber.withAlphaComponent(0.22),
            bulletColor: amber.withAlphaComponent(0.92),
            inlineCodeText: warmCoral,
            inlineCodeBackground: warmRim.withAlphaComponent(0.075),
            highlightBackground: amber.withAlphaComponent(0.24),
            highlightText: NSColor(calibratedRed: 0.992, green: 0.902, blue: 0.722, alpha: 1.0),
            checkboxFill: NSColor(calibratedRed: 0.851, green: 0.584, blue: 0.231, alpha: 1.0),
            checkboxCheckmark: NSColor(calibratedRed: 0.102, green: 0.086, blue: 0.071, alpha: 1.0),
            checkboxBorder: ivory.withAlphaComponent(0.30),
            codeBlockBorder: warmRim.withAlphaComponent(0.075),
            isCircularCheckbox: true,
            urlLinkColor: amber
        )
    }()

    fileprivate static let lightEditorTheme: MarkdownEditorTheme = {
        let ink = NSColor(hex: 0x2E2A24)
        let dim = NSColor(hex: 0x6B6256)
        let amber = NSColor(hex: 0x8F550E)
        let fill = NSColor(hex: 0xCB8C35)
        return MarkdownEditorTheme(
            bodyText: ink,
            mutedText: dim,
            disabledText: NSColor(hex: 0xB5AB9A),
            headingMarker: fill.withAlphaComponent(0.75),
            link: amber,
            incompleteLink: amber.withAlphaComponent(0.8),
            findMatchHighlight: fill.withAlphaComponent(0.30),
            findCurrentMatchHighlight: fill.withAlphaComponent(0.65),
            latexLightModeText: ink,
            latexDarkModeText: ink,
            strikethroughColor: ink.withAlphaComponent(0.42),
            blockquoteAccent: fill,
            blockquoteBackground: fill.withAlphaComponent(0.08),
            horizontalRuleColor: NSColor(hex: 0xD8CDB9),
            bulletColor: fill,
            inlineCodeText: NSColor(hex: 0x8F4A26),
            inlineCodeBackground: NSColor(hex: 0xEBE2D1),
            highlightBackground: NSColor(hex: 0xF6DFAE),
            highlightText: ink,
            checkboxFill: fill,
            checkboxCheckmark: NSColor(hex: 0xFFFAF0),
            checkboxBorder: NSColor(hex: 0xB5AB9A),
            codeBlockBorder: NSColor(hex: 0xE4DBCA),
            isCircularCheckbox: true,
            urlLinkColor: amber
        )
    }()
}

extension ObsidianSyntaxHighlighter {
    static let warmInk = ObsidianSyntaxHighlighter(
        codeBackground: NSColor(calibratedRed: 0.094, green: 0.086, blue: 0.078, alpha: 0.94), // #181614
        baseTextColor: NSColor(calibratedRed: 0.843, green: 0.812, blue: 0.761, alpha: 1.0),   // #D7CFC2
        keywordColor: NSColor(calibratedRed: 0.886, green: 0.553, blue: 0.431, alpha: 1.0),    // #E28D6E
        functionColor: NSColor(calibratedRed: 0.898, green: 0.643, blue: 0.302, alpha: 1.0),   // #E5A44D
        stringColor: NSColor(calibratedRed: 0.655, green: 0.753, blue: 0.502, alpha: 1.0),     // #A7C080
        numberColor: NSColor(calibratedRed: 0.941, green: 0.702, blue: 0.494, alpha: 1.0),     // #F0B37E
        typeColor: NSColor(calibratedRed: 0.953, green: 0.769, blue: 0.490, alpha: 1.0),       // #F3C47D
        commentColor: NSColor(calibratedRed: 0.525, green: 0.494, blue: 0.451, alpha: 1.0)     // #867E73
    )

    static let paperInk = ObsidianSyntaxHighlighter(
        codeBackground: NSColor(hex: 0xEBE2D1),
        baseTextColor: NSColor(hex: 0x3B352C),
        keywordColor: NSColor(hex: 0xA3412A),
        functionColor: NSColor(hex: 0x8F550E),
        stringColor: NSColor(hex: 0x4F6B26),
        numberColor: NSColor(hex: 0x9A4A1A),
        typeColor: NSColor(hex: 0x7A4F10),
        commentColor: NSColor(hex: 0x6B6256)
    )
}

// MARK: - Docked background

/// Background of the panel while it hangs from the top edge. Dark on notched
/// screens uses the black-to-surface gradient; light (and any screen without
/// a physical notch) fills seamlessly to the top.
struct DockedPanelBackground: View {
    let palette: NotchVisualPalette
    var hasPhysicalNotch: Bool = true

    var body: some View {
        if hasPhysicalNotch, let notchBlack = palette.notchBlack {
            LinearGradient(
                stops: [
                    .init(color: notchBlack, location: 0.0),
                    .init(color: palette.surfaceTop, location: 0.11),
                    .init(color: palette.surfaceBottom, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            LinearGradient(
                colors: [palette.surfaceTop, palette.surfaceBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

// MARK: - Environment

private struct NotchPaletteKey: EnvironmentKey {
    static let defaultValue = NotchVisualPalette.dark
}

extension EnvironmentValues {
    var notchPalette: NotchVisualPalette {
        get { self[NotchPaletteKey.self] }
        set { self[NotchPaletteKey.self] = newValue }
    }
}

extension View {
    /// Applies the theme's palette and color scheme to a panel's content.
    func notchTheme(_ theme: NotchTheme) -> some View {
        environment(\.notchPalette, theme.palette)
            .environment(\.colorScheme, theme.colorScheme)
    }
}

// MARK: - Hex helpers

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

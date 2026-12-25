import AppKit
import CoreGraphics
import Foundation
import ImageIO
import MarkdownEngine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Receipt Serrated Edge Shape

/// Draws a rectangle with 45-degree triangular sawtooth cutouts along top and bottom edges,
/// matching the CSS `conic-gradient` 9px zigzag mask from the approved prototype.
struct ReceiptZigzagShape: Shape {
    var toothWidth: CGFloat = 9
    var toothHeight: CGFloat = 4.5

    func path(in rect: CGRect) -> Path {
        guard rect.width > toothWidth, rect.height > toothHeight * 2 else {
            return Path(rect)
        }
        let count = max(1, Int((rect.width / toothWidth).rounded()))
        let actualWidth = rect.width / CGFloat(count)
        let h = min(toothHeight, actualWidth / 2)

        var path = Path()
        // Top edge left -> right: peak at tooth center, valley at tooth edges (matches conic-gradient from 135deg)
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + h))
        for i in 0..<count {
            let x0 = rect.minX + CGFloat(i) * actualWidth
            let midX = x0 + actualWidth / 2
            let x1 = x0 + actualWidth
            path.addLine(to: CGPoint(x: midX, y: rect.minY))
            path.addLine(to: CGPoint(x: x1, y: rect.minY + h))
        }

        // Right edge top -> bottom
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - h))

        // Bottom edge right -> left
        for i in stride(from: count - 1, through: 0, by: -1) {
            let x0 = rect.minX + CGFloat(i) * actualWidth
            let midX = x0 + actualWidth / 2
            path.addLine(to: CGPoint(x: midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: x0, y: rect.maxY - h))
        }

        path.closeSubpath()
        return path
    }
}

private struct DashedDividerLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

// MARK: - Paper Typography (Follows EditorFontResolver)

struct PaperFontSet {
    let resolvedEditorFont: ResolvedEditorFont?
    let usesLegacyMonospace: Bool
    private let fontLookup: EditorFontResolver.FontLookup

    init(
        snapshot: PaperSnapshot,
        fontLookup: @escaping EditorFontResolver.FontLookup = { NSFont(name: $0, size: $1) }
    ) {
        self.fontLookup = fontLookup
        if let editorFontStyle = snapshot.fontStyle {
            self.resolvedEditorFont = EditorFontResolver.resolve(style: editorFontStyle, fontLookup: fontLookup)
            self.usesLegacyMonospace = false
        } else {
            self.resolvedEditorFont = nil
            self.usesLegacyMonospace = (snapshot.style == .receipt)
        }
    }

    var isHandwrittenActive: Bool {
        resolvedEditorFont?.isHandwrittenActive == true
    }

    private var sizeBump: CGFloat {
        guard let resolved = resolvedEditorFont, resolved.isHandwrittenActive else { return 0 }
        return resolved.fontSize - EditorFontResolver.systemBodySize
    }

    var bodySize: CGFloat {
        if usesLegacyMonospace { return 13 }
        return EditorFontResolver.systemBodySize + sizeBump
    }

    func headingSize(level: Int) -> CGFloat {
        if usesLegacyMonospace {
            switch level {
            case 1: return 17
            case 2: return 15
            default: return 14
            }
        }
        switch level {
        case 1: return 18 + sizeBump
        case 2: return 16 + sizeBump
        default: return 14.5 + sizeBump
        }
    }

    var quoteSize: CGFloat {
        max(12, bodySize - 0.5)
    }

    var footerSize: CGFloat {
        usesLegacyMonospace ? 11 : (11 + sizeBump)
    }

    var imageCaptionSize: CGFloat {
        usesLegacyMonospace ? 11.5 : (11.5 + sizeBump)
    }

    var inlineCodeSize: CGFloat {
        max(11.5, bodySize - 1.5)
    }

    func nsFont(
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        monospacedDigits: Bool = false
    ) -> NSFont {
        if let resolved = resolvedEditorFont {
            return resolved.nsFont(
                size: size,
                weight: weight,
                italic: italic,
                monospacedDigits: monospacedDigits,
                fontLookup: fontLookup
            )
        }
        var base: NSFont
        if usesLegacyMonospace {
            base = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        } else if monospacedDigits {
            base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        } else {
            base = NSFont.systemFont(ofSize: size, weight: weight)
        }
        if italic {
            let converted = NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
            if converted.fontDescriptor.symbolicTraits.contains(.italic) {
                base = converted
            } else {
                base = EditorFontResolver.slantedNSFont(from: base)
            }
        }
        return base
    }

    func codeNSFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    func swiftUIFont(
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        italic: Bool = false,
        monospacedDigits: Bool = false
    ) -> Font {
        Font(nsFont(size: size, weight: weight, italic: italic, monospacedDigits: monospacedDigits) as CTFont)
    }

    func codeSwiftUIFont(size: CGFloat, weight: NSFont.Weight = .regular) -> Font {
        Font(codeNSFont(size: size, weight: weight) as CTFont)
    }

    var bodyNSFont: NSFont { nsFont(size: bodySize, weight: .regular) }
    var boldBodyNSFont: NSFont { nsFont(size: bodySize, weight: .bold) }
    var italicBodyNSFont: NSFont { nsFont(size: bodySize, weight: .regular, italic: true) }
    var boldItalicBodyNSFont: NSFont { nsFont(size: bodySize, weight: .bold, italic: true) }
    var numberedMarkerNSFont: NSFont {
        nsFont(size: bodySize, weight: isHandwrittenActive ? .regular : .medium, monospacedDigits: true)
    }
    var footerNSFont: NSFont { nsFont(size: footerSize, weight: .regular, monospacedDigits: true) }
    var inlineCodeNSFont: NSFont { codeNSFont(size: inlineCodeSize, weight: .regular) }
    var codeBlockNSFont: NSFont { codeNSFont(size: 11.5, weight: .regular) }
    var codeLanguageNSFont: NSFont { codeNSFont(size: 10, weight: .medium) }

    func headingNSFont(level: Int) -> NSFont {
        nsFont(size: headingSize(level: level), weight: .bold)
    }
}

// MARK: - Paper Sheet View

struct PaperSheetView: View {
    static let defaultWidth: CGFloat = 270

    let snapshot: PaperSnapshot
    let width: CGFloat
    let castsExportShadow: Bool
    let imageResolver: (PaperImageReference) -> NSImage?
    private let fonts: PaperFontSet

    init(
        snapshot: PaperSnapshot,
        width: CGFloat = PaperSheetView.defaultWidth,
        castsExportShadow: Bool = false,
        fontLookup: @escaping EditorFontResolver.FontLookup = { NSFont(name: $0, size: $1) },
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) {
        self.snapshot = snapshot
        self.width = width
        self.castsExportShadow = castsExportShadow
        self.imageResolver = imageResolver
        self.fonts = PaperFontSet(snapshot: snapshot, fontLookup: fontLookup)
    }

    private var style: PaperStyle { snapshot.style }

    private var horizontalPadding: CGFloat {
        style == .receipt ? 24 : 26
    }

    private var topPadding: CGFloat {
        style == .receipt ? 26 : 30
    }

    private var bottomPadding: CGFloat {
        24
    }

    private var contentWidth: CGFloat {
        max(120, width - horizontalPadding * 2)
    }

    private var bodyFontSize: CGFloat {
        fonts.bodySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            contentBlocks
            footerView
        }
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .padding(.horizontal, horizontalPadding)
        .frame(width: width, alignment: .leading)
        .foregroundStyle(style.textColor)
        .background {
            if castsExportShadow {
                paperClipShape
                    .fill(style.paperBackground)
                    .shadow(color: Color(hex: 0x281E0F).opacity(0.16), radius: 1, x: 0, y: 1)
                    .shadow(color: Color(hex: 0x281E0F).opacity(0.22), radius: 10, x: 0, y: 8)
            } else {
                paperClipShape
                    .fill(style.paperBackground)
            }
        }
    }

    private var paperClipShape: AnyShape {
        if style.hasZigzagEdges {
            return AnyShape(ReceiptZigzagShape())
        }
        return AnyShape(RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous))
    }

    @ViewBuilder
    private var contentBlocks: some View {
        let blocks = snapshot.blocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, isFirst: index == 0)
                    .padding(.top, topSpacing(for: block, previous: index > 0 ? blocks[index - 1] : nil))
            }
        }
    }

    private func topSpacing(for block: PaperBlock, previous: PaperBlock?) -> CGFloat {
        guard let previous else { return 0 }
        switch (previous, block) {
        case (.heading, _):
            return style == .receipt ? 12 : 10
        case (.todo, .todo), (.bullet, .bullet), (.numbered, .numbered):
            return 7
        case (_, .heading):
            return 16
        case (.todo, .paragraph), (.bullet, .paragraph), (.numbered, .paragraph):
            return 14
        case (_, .codeBlock), (.codeBlock, _), (_, .image), (.image, _), (_, .quote), (.quote, _):
            return 12
        case (_, .horizontalRule), (.horizontalRule, _):
            return 12
        default:
            return 10
        }
    }

    @ViewBuilder
    private func blockView(_ block: PaperBlock, isFirst: Bool) -> some View {
        switch block {
        case let .heading(level, runs):
            headingView(level: level, runs: runs, isFirst: isFirst)

        case let .paragraph(runs):
            inlineText(runs, baseSize: bodyFontSize, weight: .regular)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case let .todo(checked, indent, runs):
            todoRow(checked: checked, indent: indent, runs: runs)

        case let .bullet(indent, runs):
            bulletRow(indent: indent, runs: runs)

        case let .numbered(marker, indent, runs):
            numberedRow(marker: marker, indent: indent, runs: runs)

        case let .quote(runs):
            quoteView(runs: runs)

        case let .codeBlock(language, code):
            codeBlockView(language: language, code: code)

        case .horizontalRule:
            if style == .receipt {
                DashedDividerLine()
                    .stroke(style.dividerColor, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    .frame(height: 1.2)
            } else {
                Rectangle()
                    .fill(style.dividerColor)
                    .frame(height: 1)
            }

        case let .image(ref):
            imageBlockView(ref: ref)
        }
    }

    @ViewBuilder
    private func headingView(level: Int, runs: [PaperInlineRun], isFirst: Bool) -> some View {
        let size = fonts.headingSize(level: level)

        let isReceiptMainTitle = style == .receipt && (level == 1 || (isFirst && level <= 3))

        VStack(alignment: isReceiptMainTitle ? .center : .leading, spacing: 0) {
            inlineText(runs, baseSize: size, weight: .bold)
                .multilineTextAlignment(isReceiptMainTitle ? .center : .leading)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: isReceiptMainTitle ? .center : .leading)

            if isReceiptMainTitle {
                DashedDividerLine()
                    .stroke(style.dividerColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(height: 1.5)
                    .padding(.top, 12)
            }
        }
    }

    private func todoRow(checked: Bool, indent: Int, runs: [PaperInlineRun]) -> some View {
        HStack(alignment: .top, spacing: 10) {
            todoCheckbox(checked: checked)
                .padding(.top, fonts.isHandwrittenActive ? 3.0 : (fonts.usesLegacyMonospace ? 2.0 : 2.5))

            inlineText(runs, baseSize: bodyFontSize, weight: .regular, strikethroughAll: checked)
                .lineSpacing(4)
                .opacity(checked ? 0.60 : 1.0)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indent) * 14)
    }

    private func todoCheckbox(checked: Bool) -> some View {
        ZStack {
            if style == .receipt {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(checked ? style.checkboxFillColor : .clear)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .strokeBorder(
                        checked ? style.checkboxFillColor : style.checkboxBorderColor,
                        lineWidth: 1.5
                    )
            } else {
                Circle()
                    .fill(checked ? style.checkboxFillColor : .clear)
                Circle()
                    .strokeBorder(
                        checked ? style.checkboxFillColor : style.checkboxBorderColor,
                        lineWidth: 1.5
                    )
            }

            if checked {
                Path { p in
                    p.move(to: CGPoint(x: 3.8, y: 7.7))
                    p.addLine(to: CGPoint(x: 6.4, y: 10.3))
                    p.addLine(to: CGPoint(x: 11.4, y: 4.9))
                }
                .stroke(
                    style.checkboxCheckmarkColor,
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .frame(width: 15, height: 15)
    }

    private func bulletRow(indent: Int, runs: [PaperInlineRun]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(style.accentColor.opacity(0.82))
                .frame(width: 4.5, height: 4.5)
                .padding(.top, bodyFontSize * 0.52)

            inlineText(runs, baseSize: bodyFontSize, weight: .regular)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indent) * 14)
    }

    private func numberedRow(marker: String, indent: Int, runs: [PaperInlineRun]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(marker)
                .font(Font(fonts.numberedMarkerNSFont as CTFont))
                .foregroundStyle(style.mutedTextColor)
                .frame(minWidth: 18, alignment: .trailing)

            inlineText(runs, baseSize: bodyFontSize, weight: .regular)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(indent) * 14)
    }

    private func quoteView(runs: [PaperInlineRun]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(style.accentColor.opacity(0.80))
                .frame(width: 2.5)

            inlineText(runs, baseSize: fonts.quoteSize, weight: .regular)
                .foregroundStyle(style.mutedTextColor)
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(style.quoteBackgroundColor, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)
    }

    private func codeBlockView(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let language, !language.isEmpty {
                Text(language)
                    .font(Font(fonts.codeLanguageNSFont as CTFont))
                    .foregroundStyle(style.mutedTextColor)
            }
            Text(code)
                .font(Font(fonts.codeBlockNSFont as CTFont))
                .foregroundStyle(style.textColor.opacity(0.92))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(style.codeBackgroundColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    @ViewBuilder
    private func imageBlockView(ref: PaperImageReference) -> some View {
        if let nsImage = imageResolver(ref), nsImage.size.width > 0, nsImage.size.height > 0 {
            let aspect = nsImage.size.height / nsImage.size.width
            let drawWidth = contentWidth
            let drawHeight = min(max(drawWidth * aspect, 36), 420)
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: drawWidth, height: drawHeight)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(style.dividerColor.opacity(0.45), lineWidth: 0.5)
                }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "photo")
                    .font(.system(size: 11))
                Text(ref.displayName)
                    .font(fonts.swiftUIFont(size: fonts.imageCaptionSize))
                    .lineLimit(1)
            }
            .foregroundStyle(style.mutedTextColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.codeBackgroundColor, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    private var footerView: some View {
        VStack(spacing: 0) {
            if style == .receipt {
                DashedDividerLine()
                    .stroke(style.dividerColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(height: 1.5)
                    .padding(.top, 18)
                    .padding(.bottom, 12)
            } else {
                Spacer().frame(height: 18)
            }

            HStack {
                Text(snapshot.formattedDate)
                Spacer(minLength: 8)
                Text(snapshot.formattedTime)
            }
            .font(Font(fonts.footerNSFont as CTFont))
            .foregroundStyle(style.textColor.opacity(style.footerOpacity))
        }
    }

    private func inlineText(
        _ runs: [PaperInlineRun],
        baseSize: CGFloat,
        weight: NSFont.Weight,
        strikethroughAll: Bool = false
    ) -> Text {
        var combined = AttributedString()
        for run in runs {
            var part: AttributedString
            switch run {
            case let .text(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: weight)
            case let .bold(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: .bold)
            case let .italic(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: weight, italic: true)
            case let .boldItalic(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: .bold, italic: true)
            case let .strikethrough(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: weight)
                part.strikethroughStyle = .single
                part.foregroundColor = style.mutedTextColor
            case let .highlight(str):
                part = AttributedString(str)
                part.font = fonts.swiftUIFont(size: baseSize, weight: weight)
                part.backgroundColor = style.highlightBackgroundColor
            case let .code(str):
                part = AttributedString(" \(str) ")
                part.font = fonts.codeSwiftUIFont(size: max(11.5, baseSize - 1.5), weight: .regular)
                part.backgroundColor = style.codeBackgroundColor
            case let .link(label, _):
                part = AttributedString(label)
                part.font = fonts.swiftUIFont(size: baseSize, weight: weight)
                part.foregroundColor = style.linkColor
                part.underlineStyle = .single
            }
            if strikethroughAll {
                part.strikethroughStyle = .single
            }
            combined.append(part)
        }
        return Text(combined)
    }
}

// MARK: - 2x Full-Length Exporter (WeChat-Safe Opaque Margin)

enum PrintExportResult: Sendable {
    case success(PrintPaperExporter.RenderedExport)
    case exceedsBudget
    case renderFailed
}

@MainActor
enum PrintPaperExporter {
    static let defaultPaperWidth: CGFloat = PaperSheetView.defaultWidth
    static let exportMargin: CGFloat = 24
    static let exportScale: CGFloat = 2.0
    /// Minimum allowed export scale (1.5x -> ~477px wide) so exported text is always crisp.
    static let minExportScale: CGFloat = 1.5
    /// Total pixel budget (~28 MP: holds up to ~22,000pt / ~500 lines at full 2.0x,
    /// and ~39,000pt / ~900 lines down to 1.5x before rejecting extreme lengths).
    static let maxExportPixels: Int = 28_000_000
    /// Tile band pixel height (divisible by both 2 and 3 so 2.0x and 1.5x band edges land on
    /// exact integer point & pixel coordinates while staying well below Metal's 16,384px texture cap).
    static let maxTilePixelHeight: Int = 7998

    struct RenderedExport: @unchecked Sendable {
        let pngData: Data
        let nsImage: NSImage
        let pixelSize: CGSize
        let pointSize: CGSize
    }

    /// Strict image lookup: if an explicit assetID or filePath exists, never fall back
    /// to another image sharing the same displayName.
    static func imageResolver(imageStore: LocalImageStore?) -> (PaperImageReference) -> NSImage? {
        return { ref in
            if let assetID = ref.assetID, !assetID.isEmpty {
                guard let imageStore else { return nil }
                return imageStore.image(for: EmbeddedImageRequest(name: assetID, id: assetID))
            }
            if let filePath = ref.filePath, !filePath.isEmpty {
                let expanded = (filePath as NSString).expandingTildeInPath
                let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
                let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true,
                      let data = try? Data(contentsOf: resolved),
                      let image = NSImage(data: data),
                      image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil else {
                    return nil
                }
                return image
            }
            guard let imageStore else { return nil }
            return imageStore.image(for: EmbeddedImageRequest(name: ref.displayName, id: nil))
        }
    }

    /// Computes export scale in `[minExportScale, requestedScale]`, or returns `nil` when even
    /// `minExportScale` (1.5x) exceeds `maxExportPixels`.
    static func resolvedScale(for pointSize: CGSize, requestedScale: CGFloat = exportScale) -> CGFloat? {
        let w = max(pointSize.width, 1)
        let h = max(pointSize.height, 1)
        let areaAtMin = w * h * minExportScale * minExportScale
        guard areaAtMin <= CGFloat(maxExportPixels) else {
            return nil
        }
        let areaAtRequested = w * h * requestedScale * requestedScale
        if areaAtRequested <= CGFloat(maxExportPixels) {
            return requestedScale
        }
        let fitted = sqrt(CGFloat(maxExportPixels) / (w * h))
        // Snap down to 0.05 increments above minExportScale for clean pixel ratios
        let snapped = max(minExportScale, floor(fitted * 20) / 20)
        return min(snapped, requestedScale)
    }

    /// Measures the exact unconstrained height of a `PaperSheetView` at the given width.
    static func measurePaperHeight(
        snapshot: PaperSnapshot,
        width: CGFloat = defaultPaperWidth,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) -> CGFloat {
        let view = PaperSheetView(snapshot: snapshot, width: width, imageResolver: imageResolver)
            .environment(\.colorScheme, snapshot.style == .ink ? .dark : .light)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 10000)
        let fitting = host.fittingSize
        return max(ceil(fitting.height), 96)
    }

    /// Synchronous convenience wrapper returning `RenderedExport?`.
    static func renderExport(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) -> RenderedExport? {
        guard case let .success(export) = renderExportResult(
            snapshot: snapshot,
            paperWidth: paperWidth,
            margin: margin,
            scale: scale,
            imageResolver: imageResolver
        ) else {
            return nil
        }
        return export
    }

    static func renderExportResult(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) -> PrintExportResult {
        guard let plan = makePlan(snapshot: snapshot, paperWidth: paperWidth, margin: margin,
                                  requestedScale: scale, imageResolver: imageResolver) else { return .exceedsBudget }
        guard let context = makeCanvas(plan) else { return .renderFailed }
        for y in stride(from: 0, to: plan.height, by: maxTilePixelHeight) {
            guard let tile = plan.render(y) else { return .renderFailed }
            draw(tile, into: context)
        }
        return encode(context, pointSize: plan.pointSize).map(PrintExportResult.success) ?? .renderFailed
    }

    // Main actor isolation serializes admission. A cancelled job retains its slot
    // until its last draw/encode has actually returned.
    private static var exporting = false
    private static var waiting: [CheckedContinuation<Void, Never>] = []

    static func renderExportResultAsync(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) async -> PrintExportResult {
        guard !Task.isCancelled else { return .renderFailed }
        if exporting {
            await withCheckedContinuation { waiting.append($0) }
        }
        exporting = true
        defer {
            if waiting.isEmpty { exporting = false }
            else { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled else { return .renderFailed }
        guard let plan = makePlan(snapshot: snapshot, paperWidth: paperWidth, margin: margin,
                                  requestedScale: scale, imageResolver: imageResolver) else { return .exceedsBudget }
        return await assemble(plan)
    }

    // Stay in the caller's task so cancellation propagates through drawing and PNG output.
    nonisolated private static func assemble(_ plan: TilePlan) async -> PrintExportResult {
        guard !Task.isCancelled, let context = makeCanvas(plan) else { return .renderFailed }
        for y in stride(from: 0, to: plan.height, by: plan.bandHeight) {
            await Task.yield()
            guard !Task.isCancelled, let tile = await plan.render(y), !Task.isCancelled else { return .renderFailed }
            draw(tile, into: context)
        }
        guard !Task.isCancelled, let result = encode(context, pointSize: plan.pointSize),
              !Task.isCancelled else { return .renderFailed }
        return .success(result)
    }

    static func renderExportAsync(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) async -> RenderedExport? {
        guard case let .success(export) = await renderExportResultAsync(
            snapshot: snapshot,
            paperWidth: paperWidth,
            margin: margin,
            scale: scale,
            imageResolver: imageResolver
        ) else {
            return nil
        }
        return export
    }

    private struct RenderedTile: @unchecked Sendable {
        let topPixelY: Int
        let pixelHeight: Int
        let cgImage: CGImage
    }

    private struct TilePlan: Sendable {
        let width: Int
        let height: Int
        let pointSize: CGSize
        let bandHeight: Int
        let backdrop: CGColor
        let render: @MainActor @Sendable (Int) -> RenderedTile?
    }

    private static func makePlan(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat,
        margin: CGFloat,
        requestedScale: CGFloat,
        imageResolver: @escaping (PaperImageReference) -> NSImage?
    ) -> TilePlan? {
        let paperHeight = measurePaperHeight(snapshot: snapshot, width: paperWidth, imageResolver: imageResolver)
        let totalPointSize = CGSize(
            width: paperWidth + margin * 2,
            height: paperHeight + margin * 2
        )
        guard let resolvedScale = resolvedScale(for: totalPointSize, requestedScale: requestedScale) else {
            return nil
        }

        let totalPixelWidth = max(1, Int(round(totalPointSize.width * resolvedScale)))
        let totalPixelHeight = max(1, Int(round(totalPointSize.height * resolvedScale)))

        let fullExportView = ZStack(alignment: .topLeading) {
            snapshot.style.exportBackdropColor
            PaperSheetView(
                snapshot: snapshot,
                width: paperWidth,
                castsExportShadow: true,
                imageResolver: imageResolver
            )
            .padding(margin)
        }
        .frame(width: totalPointSize.width, height: totalPointSize.height, alignment: .topLeading)
        .environment(\.colorScheme, snapshot.style == .ink ? .dark : .light)

        let backdrop = snapshot.style.exportBackdropNSColor.usingColorSpace(.sRGB) ?? .white
        return TilePlan(width: totalPixelWidth, height: totalPixelHeight, pointSize: totalPointSize,
                        bandHeight: maxTilePixelHeight, backdrop: backdrop.cgColor) { pixelY in
            guard !Task.isCancelled else { return nil }
            return autoreleasepool {
                let bandPixelHeight = min(maxTilePixelHeight, totalPixelHeight - pixelY)
                let bandStartPt = CGFloat(pixelY) / resolvedScale
                let bandHeightPt = CGFloat(bandPixelHeight) / resolvedScale

                let bandView = fullExportView
                    .offset(y: -bandStartPt)
                    .frame(width: totalPointSize.width, height: bandHeightPt, alignment: .topLeading)
                    .clipped()

                let renderer = ImageRenderer(content: bandView)
                renderer.scale = resolvedScale
                renderer.proposedSize = ProposedViewSize(width: totalPointSize.width, height: bandHeightPt)
                renderer.isOpaque = true
                guard let bandCG = renderer.cgImage else { return nil }
                return RenderedTile(topPixelY: pixelY, pixelHeight: bandPixelHeight, cgImage: bandCG)
            }
        }
    }

    nonisolated private static func makeCanvas(_ plan: TilePlan) -> CGContext? {
        let pixelWidth = plan.width, pixelHeight = plan.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(plan.backdrop)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        return ctx
    }

    nonisolated private static func draw(_ tile: RenderedTile, into ctx: CGContext) {
        let rect = CGRect(x: 0, y: ctx.height - tile.topPixelY - tile.pixelHeight,
                          width: ctx.width, height: tile.pixelHeight)
        ctx.draw(tile.cgImage, in: rect)
    }

    nonisolated private static func encode(_ ctx: CGContext, pointSize totalPointSize: CGSize) -> RenderedExport? {
        let pixelWidth = ctx.width, pixelHeight = ctx.height
        guard !Task.isCancelled, let opaqueCG = ctx.makeImage() else { return nil }
        // A short write tells ImageIO to stop if cancellation arrives during compression.
        let output = NSMutableData()
        var callbacks = CGDataConsumerCallbacks(putBytes: { info, buffer, count in
            guard !Task.isCancelled, let info else { return 0 }
            Unmanaged<NSMutableData>.fromOpaque(info).takeUnretainedValue().append(buffer, length: count)
            return count
        }, releaseConsumer: nil)
        guard let consumer = CGDataConsumer(info: Unmanaged.passUnretained(output).toOpaque(), cbks: &callbacks),
              let encoder = CGImageDestinationCreateWithDataConsumer(consumer, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        let dpi = 72 * CGFloat(pixelWidth) / totalPointSize.width
        CGImageDestinationAddImage(encoder, opaqueCG, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        guard !Task.isCancelled, CGImageDestinationFinalize(encoder), !Task.isCancelled else { return nil }
        let pngData = output as Data
        let rep = NSBitmapImageRep(cgImage: opaqueCG)
        rep.size = totalPointSize
        let nsImage = NSImage(size: totalPointSize)
        nsImage.addRepresentation(rep)

        return RenderedExport(
            pngData: pngData,
            nsImage: nsImage,
            pixelSize: CGSize(width: pixelWidth, height: pixelHeight),
            pointSize: totalPointSize
        )
    }

    /// Copies the rendered 2x PNG (+ TIFF fallback) to the specified pasteboard.
    @discardableResult
    static func copyToPasteboard(
        _ export: RenderedExport,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        pasteboard.clearContents()
        let wrotePNG = pasteboard.setData(export.pngData, forType: .png)
        if let tiffData = export.nsImage.tiffRepresentation {
            pasteboard.setData(tiffData, forType: .tiff)
        }
        return wrotePNG
    }

    static var temporaryShareDirectoryURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchNotesShares", isDirectory: true)
    }

    /// Writes the rendered PNG to a temporary file URL suitable for `NSSharingServicePicker`
    /// (AirDrop, WeChat, Mail, Messages, etc.).
    static func writeTemporaryPNG(_ export: RenderedExport, prefix: String = "NotchNotes") -> URL? {
        let dir = temporaryShareDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let url = dir.appendingPathComponent("\(prefix)-\(stamp)-\(UUID().uuidString.prefix(6)).png")
        do {
            try export.pngData.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Cleans up orphaned temporary share PNG files older than `olderThan` seconds.
    static func cleanupStaleTemporaryShares(
        olderThan maxAge: TimeInterval = 3600,
        in directory: URL? = nil
    ) {
        let dir = directory ?? temporaryShareDirectoryURL
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for item in items {
            let values = try? item.resourceValues(forKeys: [.contentModificationDateKey])
            if let modDate = values?.contentModificationDate, modDate < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }

    static func defaultSuggestedFilename(for snapshot: PaperSnapshot) -> String {
        let compactDate = snapshot.formattedDate.replacingOccurrences(of: ".", with: "")
        let compactTime = snapshot.formattedTime.replacingOccurrences(of: ":", with: "")
        return "note-\(compactDate)-\(compactTime).png"
    }
}

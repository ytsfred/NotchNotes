import AppKit
import CoreGraphics
import Foundation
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

// MARK: - Paper Sheet View

struct PaperSheetView: View {
    static let defaultWidth: CGFloat = 270

    let snapshot: PaperSnapshot
    let width: CGFloat
    let imageResolver: (PaperImageReference) -> NSImage?

    init(
        snapshot: PaperSnapshot,
        width: CGFloat = PaperSheetView.defaultWidth,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) {
        self.snapshot = snapshot
        self.width = width
        self.imageResolver = imageResolver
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
        style == .receipt ? 13 : 14
    }

    private var fontDesign: Font.Design {
        style.usesMonospaceBody ? .monospaced : .default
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
        .background(style.paperBackground)
        .foregroundStyle(style.textColor)
        .clipShape(paperClipShape)
        .compositingGroup()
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
        let size: CGFloat = {
            switch level {
            case 1: return style == .receipt ? 17 : 18
            case 2: return style == .receipt ? 15 : 16
            default: return style == .receipt ? 14 : 14.5
            }
        }()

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
                .padding(.top, style == .receipt ? 2 : 2.5)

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
        HStack(alignment: .top, spacing: 6) {
            Text(marker)
                .font(.system(size: bodyFontSize, weight: .medium, design: fontDesign).monospacedDigit())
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

            inlineText(runs, baseSize: max(12, bodyFontSize - 0.5), weight: .regular)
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
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(style.mutedTextColor)
            }
            Text(code)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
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
                    .font(.system(size: 11.5, design: fontDesign))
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
            .font(.system(size: 11, weight: .regular, design: fontDesign).monospacedDigit())
            .foregroundStyle(style.textColor.opacity(style.footerOpacity))
        }
    }

    private func inlineText(
        _ runs: [PaperInlineRun],
        baseSize: CGFloat,
        weight: Font.Weight,
        strikethroughAll: Bool = false
    ) -> Text {
        var combined = AttributedString()
        for run in runs {
            var part: AttributedString
            switch run {
            case let .text(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: weight, design: fontDesign)
            case let .bold(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: .bold, design: fontDesign)
            case let .italic(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: weight, design: fontDesign).italic()
            case let .boldItalic(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: .bold, design: fontDesign).italic()
            case let .strikethrough(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: weight, design: fontDesign)
                part.strikethroughStyle = .single
                part.foregroundColor = style.mutedTextColor
            case let .highlight(str):
                part = AttributedString(str)
                part.font = .system(size: baseSize, weight: weight, design: fontDesign)
                part.backgroundColor = style.highlightBackgroundColor
            case let .code(str):
                part = AttributedString(" \(str) ")
                part.font = .system(size: max(11.5, baseSize - 1), weight: .regular, design: .monospaced)
                part.backgroundColor = style.codeBackgroundColor
            case let .link(label, _):
                part = AttributedString(label)
                part.font = .system(size: baseSize, weight: weight, design: fontDesign)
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

@MainActor
enum PrintPaperExporter {
    static let defaultPaperWidth: CGFloat = PaperSheetView.defaultWidth
    static let exportMargin: CGFloat = 24
    static let exportScale: CGFloat = 2.0
    /// Hard pixel budget for exported images so ultra-long notes uniformly lower scale
    /// rather than truncating content or exhausting memory.
    static let maxExportPixels: Int = 16_000_000
    static let maxExportPixelDimension: Int = 12_000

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
                guard FileManager.default.fileExists(atPath: expanded) else { return nil }
                return NSImage(contentsOfFile: expanded)
            }
            guard let imageStore else { return nil }
            return imageStore.image(for: EmbeddedImageRequest(name: ref.displayName, id: nil))
        }
    }

    static func effectiveScale(for pointSize: CGSize, requestedScale: CGFloat = exportScale) -> CGFloat {
        let w = max(pointSize.width, 1)
        let h = max(pointSize.height, 1)
        let maxDimScale = CGFloat(maxExportPixelDimension) / max(w, h)
        let maxAreaScale = sqrt(CGFloat(maxExportPixels) / (w * h))
        let resolved = min(requestedScale, maxDimScale, maxAreaScale)
        return max(min(resolved, requestedScale), 0.5)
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

    /// Renders the complete untruncated paper at up to 2x resolution (uniformly lowered when exceeding pixel budget)
    /// onto an opaque soft-matte margin with realistic drop shadows, ensuring zero alpha channel so pasting into WeChat never shows black edges.
    static func renderExport(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) -> RenderedExport? {
        guard let rendered = renderCGImageOnMainActor(
            snapshot: snapshot,
            paperWidth: paperWidth,
            margin: margin,
            requestedScale: scale,
            imageResolver: imageResolver
        ) else {
            return nil
        }
        return Self.encodeOpaquePNG(
            cgImage: rendered.cgImage,
            pointSize: rendered.pointSize,
            backdropColor: snapshot.style.exportBackdropNSColor
        )
    }

    /// Renders SwiftUI view on `@MainActor`, then performs opaque compositing + PNG encoding
    /// on a background worker thread so ultra-long notes never block the UI thread.
    static func renderExportAsync(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat = defaultPaperWidth,
        margin: CGFloat = exportMargin,
        scale: CGFloat = exportScale,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) async -> RenderedExport? {
        guard let rendered = renderCGImageOnMainActor(
            snapshot: snapshot,
            paperWidth: paperWidth,
            margin: margin,
            requestedScale: scale,
            imageResolver: imageResolver
        ) else {
            return nil
        }
        let cgImage = rendered.cgImage
        let pointSize = rendered.pointSize
        let backdrop = snapshot.style.exportBackdropNSColor
        return await Task.detached(priority: .userInitiated) {
            Self.encodeOpaquePNG(cgImage: cgImage, pointSize: pointSize, backdropColor: backdrop)
        }.value
    }

    private static func renderCGImageOnMainActor(
        snapshot: PaperSnapshot,
        paperWidth: CGFloat,
        margin: CGFloat,
        requestedScale: CGFloat,
        imageResolver: @escaping (PaperImageReference) -> NSImage?
    ) -> (cgImage: CGImage, pointSize: CGSize)? {
        let paperHeight = measurePaperHeight(snapshot: snapshot, width: paperWidth, imageResolver: imageResolver)
        let totalPointSize = CGSize(
            width: paperWidth + margin * 2,
            height: paperHeight + margin * 2
        )
        let resolvedScale = effectiveScale(for: totalPointSize, requestedScale: requestedScale)

        let exportView = ZStack {
            snapshot.style.exportBackdropColor
            PaperSheetView(snapshot: snapshot, width: paperWidth, imageResolver: imageResolver)
                .shadow(color: Color(hex: 0x281E0F).opacity(0.16), radius: 1, x: 0, y: 1)
                .shadow(color: Color(hex: 0x281E0F).opacity(0.22), radius: 10, x: 0, y: 8)
                .padding(margin)
        }
        .frame(width: totalPointSize.width, height: totalPointSize.height)
        .environment(\.colorScheme, snapshot.style == .ink ? .dark : .light)

        let renderer = ImageRenderer(content: exportView)
        renderer.scale = resolvedScale
        renderer.proposedSize = ProposedViewSize(totalPointSize)
        renderer.isOpaque = true

        guard let renderedCG = renderer.cgImage else { return nil }
        return (renderedCG, totalPointSize)
    }

    nonisolated private static func encodeOpaquePNG(
        cgImage renderedCG: CGImage,
        pointSize totalPointSize: CGSize,
        backdropColor: NSColor
    ) -> RenderedExport? {
        let pixelWidth = renderedCG.width
        let pixelHeight = renderedCG.height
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

        let backdrop = backdropColor.usingColorSpace(.sRGB) ?? .white
        ctx.setFillColor(backdrop.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.draw(renderedCG, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        guard let opaqueCG = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: opaqueCG)
        rep.size = totalPointSize
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }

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

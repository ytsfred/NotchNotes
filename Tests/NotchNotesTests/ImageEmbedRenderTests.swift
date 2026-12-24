import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
@Suite(.serialized)
struct ImageEmbedRenderTests {
    private func makeTestImageData(width: Int = 800, height: Int = 360) -> Data {
        let img = NSImage(size: NSSize(width: width, height: height))
        img.lockFocus()
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        NSColor(srgbRed: 0.90, green: 0.35, blue: 0.12, alpha: 1.0).setFill()
        rect.fill()
        NSColor(srgbRed: 0.14, green: 0.18, blue: 0.24, alpha: 1.0).setFill()
        rect.insetBy(dx: 14, dy: 14).fill()
        img.unlockFocus()
        let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
        return rep.representation(using: .png, properties: [:])!
    }

    private struct Host {
        let textView: NativeTextView
        let window: NSWindow
        let embedTokenText: String
        let cleanup: @MainActor () -> Void
    }

    private func makeHost(theme: NotchTheme = .light) throws -> Host {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImageEmbedRenderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let imageStore = LocalImageStore(baseDirectoryURL: tempDir)
        let embed = try #require(imageStore.saveImageData(makeTestImageData(), name: "demo-card"))
        var markdown = "配图前一行文字：\n\(embed)\n配图后一行文字。"

        let binding = Binding<String>(get: { markdown }, set: { markdown = $0 })
        let config = MarkdownEditorConfiguration(
            theme: theme.editorTheme,
            services: MarkdownEditorServices(images: imageStore, syntaxHighlighter: theme.syntaxHighlighter),
            imageEmbed: ImageEmbedStyle(fallbackMaxWidth: 440, paragraphSpacing: 6, imageGap: 6),
            scrollers: .vertical,
            textInsets: TextInsets(horizontal: 20, vertical: 14)
        )
        let wrapper = NativeTextViewWrapper(
            text: binding,
            configuration: config,
            fontName: NSFont.systemFont(ofSize: NoteMetrics.body).fontName,
            fontSize: NoteMetrics.body,
            documentId: UUID().uuidString,
            isEditable: true
        )
        let size = CGSize(width: 480, height: 480)
        let hosting = NSHostingView(rootView: wrapper)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: theme.appearanceName)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        hosting.layoutSubtreeIfNeeded()

        func findTV(_ v: NSView) -> NativeTextView? {
            if let tv = v as? NativeTextView { return tv }
            for sub in v.subviews { if let m = findTV(sub) { return m } }
            return nil
        }
        let tv = try #require(findTV(hosting))
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        tv.textLayoutManager?.ensureLayout(for: tv.textLayoutManager!.documentRange)

        return Host(textView: tv, window: window, embedTokenText: embed) {
            window.contentView = nil
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func fragment(at offset: Int, in textView: NativeTextView) -> NSTextLayoutFragment? {
        guard let tlm = textView.textLayoutManager,
              let tcs = tlm.textContentManager as? NSTextContentStorage,
              let loc = tcs.location(tcs.documentRange.location, offsetBy: offset) else {
            return nil
        }
        var found: NSTextLayoutFragment?
        tlm.enumerateTextLayoutFragments(from: loc, options: [.ensuresLayout]) { frag in
            found = frag
            return false
        }
        return found
    }

    @Test func collapsedImageEmbedUsesSingleLineHeightWithoutExtraVerticalGapAndDrawsFullImage() throws {
        let host = try makeHost(theme: .light)
        defer { host.cleanup() }
        let tv = host.textView
        let ns = tv.string as NSString

        let beforeLoc = ns.range(of: "配图前一行文字：").location
        let imageLoc = ns.range(of: "![[").location
        let afterLoc = ns.range(of: "配图后一行文字。").location

        let beforeFrag = try #require(fragment(at: beforeLoc, in: tv))
        let imageFrag = try #require(fragment(at: imageLoc, in: tv))
        let afterFrag = try #require(fragment(at: afterLoc, in: tv))

        let expectedBounds = try #require(
            tv.textStorage?.attribute(.latexBounds, at: imageLoc + 3, effectiveRange: nil) as? NSValue
        ).rectValue
        #expect(expectedBounds.width > 300)
        #expect(expectedBounds.height > 150)

        // Collapsed image paragraph must NOT wrap onto 3 stacked line fragments.
        #expect(
            imageFrag.textLineFragments.count == 1,
            "Collapsed image embed wrapped into \(imageFrag.textLineFragments.count) lines instead of 1"
        )
        #expect(
            imageFrag.layoutFragmentFrame.height <= expectedBounds.height + 24,
            "Image paragraph height \(imageFrag.layoutFragmentFrame.height)pt is bloated vs image height \(expectedBounds.height)pt"
        )

        // Render textView and measure actual orange image border pixel span (top & bottom).
        tv.layoutSubtreeIfNeeded()
        let rep = try #require(tv.bitmapImageRepForCachingDisplay(in: tv.bounds))
        tv.cacheDisplay(in: tv.bounds, to: rep)
        let scaleX = CGFloat(rep.pixelsWide) / max(tv.bounds.width, 1)
        let scaleY = CGFloat(rep.pixelsHigh) / max(tv.bounds.height, 1)
        let sampleX = Int((tv.bounds.width * 0.5) * scaleX)

        func isOrangeBorder(_ c: NSColor) -> Bool {
            c.alphaComponent > 0.9 && c.redComponent > 0.75 && c.greenComponent < 0.55 && c.blueComponent < 0.35
        }

        var firstOrangeY: CGFloat?
        var lastOrangeY: CGFloat?
        for py in 0..<rep.pixelsHigh {
            if let c = rep.colorAt(x: sampleX, y: py)?.usingColorSpace(.sRGB), isOrangeBorder(c) {
                let ptY = CGFloat(py) / scaleY
                if firstOrangeY == nil { firstOrangeY = ptY }
                lastOrangeY = ptY
            }
        }

        let topY = try #require(firstOrangeY, "Rendered embedded image was not drawn visibly in textView")
        let bottomY = try #require(lastOrangeY)
        let drawnHeight = bottomY - topY

        // Also verify horizontal span along the top orange border (no left/right clipping or shift).
        let borderMidPy = min(max(Int(((topY + 2.0) * scaleY).rounded()), 0), rep.pixelsHigh - 1)
        var firstOrangeX: CGFloat?
        var lastOrangeX: CGFloat?
        for px in 0..<rep.pixelsWide {
            if let c = rep.colorAt(x: px, y: borderMidPy)?.usingColorSpace(.sRGB), isOrangeBorder(c) {
                let ptX = CGFloat(px) / scaleX
                if firstOrangeX == nil { firstOrangeX = ptX }
                lastOrangeX = ptX
            }
        }
        let leftX = try #require(firstOrangeX, "Top orange border not found horizontally")
        let rightX = try #require(lastOrangeX)
        let drawnWidth = rightX - leftX

        // Full image width & height must be drawn without clipping.
        #expect(
            abs(drawnHeight - expectedBounds.height) <= 4,
            "Drawn image height \(drawnHeight)pt does not match expected \(expectedBounds.height)pt"
        )
        #expect(
            abs(drawnWidth - expectedBounds.width) <= 4,
            "Drawn image width \(drawnWidth)pt does not match expected \(expectedBounds.width)pt"
        )
        #expect(
            abs(leftX - tv.textContainerOrigin.x) <= 4,
            "Image left edge \(leftX)pt shifted away from textContainerOrigin.x \(tv.textContainerOrigin.x)pt"
        )

        // Gap between previous line bottom and image top must be tight (<= 16pt), NOT ~198pt blank gap.
        let originY = tv.textContainerOrigin.y
        let beforeBottomY = originY + beforeFrag.layoutFragmentFrame.maxY
        let afterTopY = originY + afterFrag.layoutFragmentFrame.minY
        #expect(
            topY - beforeBottomY <= 16,
            "Excessive blank gap above image: \(topY - beforeBottomY)pt"
        )
        #expect(
            afterTopY - bottomY <= 16,
            "Excessive blank gap below image: \(afterTopY - bottomY)pt"
        )
    }

    @Test func clickingRenderedImageExpandsSourceAndAdjacentLinesHitAccurately() throws {
        let host = try makeHost(theme: .light)
        defer { host.cleanup() }
        let tv = host.textView
        let ns = tv.string as NSString

        let beforeLoc = ns.range(of: "配图前一行文字：").location
        let imageLoc = ns.range(of: "![[").location
        let afterLoc = ns.range(of: "配图后一行文字。").location

        let beforeFrag = try #require(fragment(at: beforeLoc, in: tv))
        let imageFrag = try #require(fragment(at: imageLoc, in: tv))
        let originX = tv.textContainerOrigin.x
        let originY = tv.textContainerOrigin.y

        // 1. Hit-testing the center of the rendered image resolves inside the image embed token.
        let imageMidPoint = CGPoint(
            x: originX + 120,
            y: originY + imageFrag.layoutFragmentFrame.midY
        )
        let hitIndex = tv.characterIndexForInsertion(at: imageMidPoint)
        let imageTokenRange = ns.range(of: host.embedTokenText)
        #expect(
            hitIndex >= imageTokenRange.location && hitIndex <= NSMaxRange(imageTokenRange),
            "Click at image center hit index \(hitIndex), outside token \(imageTokenRange)"
        )

        // Selecting that location activates visibleSource mode (`latexBlockOffsetY` applied).
        tv.setSelectedRange(NSRange(location: min(hitIndex, NSMaxRange(imageTokenRange) - 1), length: 0))
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let offsetY = tv.textStorage?.attribute(.latexBlockOffsetY, at: imageLoc, effectiveRange: nil) as? CGFloat
        #expect(offsetY != nil && (offsetY ?? 0) > 0, "Selecting image embed did not switch to visibleSource mode")

        // 2. Hit-testing the line above and below the image resolves accurately to those lines.
        let beforePoint = CGPoint(x: originX + 24, y: originY + beforeFrag.layoutFragmentFrame.midY)
        let beforeHit = tv.characterIndexForInsertion(at: beforePoint)
        let beforeLineRange = ns.lineRange(for: NSRange(location: beforeLoc, length: 0))
        #expect(NSLocationInRange(beforeHit, beforeLineRange) || beforeHit == NSMaxRange(beforeLineRange))

        let afterFragExpanded = try #require(fragment(at: afterLoc, in: tv))
        let afterPoint = CGPoint(x: originX + 24, y: originY + afterFragExpanded.layoutFragmentFrame.midY)
        let afterHit = tv.characterIndexForInsertion(at: afterPoint)
        let afterLineRange = ns.lineRange(for: NSRange(location: afterLoc, length: 0))
        #expect(
            afterHit >= afterLineRange.location && afterHit <= NSMaxRange(afterLineRange),
            "Click on line below image hit \(afterHit), expected within \(afterLineRange)"
        )
    }
}

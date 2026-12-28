import AppKit
import MarkdownEngine
import NotchNotesCore
import SwiftUI

/// Cache key capturing every visual dependency of a rendered page snapshot.
/// Any change in note/todo content, viewport size, Retina scale, theme/appearance,
/// font style, language, placement insets, or scroll offset automatically misses cache.
struct NotePageSnapshotKey: Hashable, Sendable {
    let page: NotebookPage
    let contentFingerprint: Int
    let widthPx: Int
    let heightPx: Int
    let scaleBucket: Int
    let theme: NotchTheme
    let fontStyle: EditorFontStyle
    let language: AppLanguage
    let isPinned: Bool
    let scrollYBucket: Int
    let selectionLocation: Int
    let selectionLength: Int
    let imageStoreVersion: Int
}

/// Renders and LRU-caches Retina-scale, pixel-identical page snapshots for
/// Markdown notes (via `MarkdownOffscreenRenderer`, using the exact same `ClampedScrollView` +
/// `NativeTextView` + `WarmInkEditorConfigCache` pipeline as the live editor).
@MainActor
final class NotePageSnapshotCache {
    static let maxEntries = 16

    private struct CacheEntry {
        let key: NotePageSnapshotKey
        let image: NSImage
        var lastAccessTick: UInt64
    }

    private var entries: [NotePageSnapshotKey: CacheEntry] = [:]
    private var accessTick: UInt64 = 0
    private var imageStoreVersion: Int = 0
    private let markdownRenderer = MarkdownOffscreenRenderer()
    private var prewarmTimers: [Timer] = []

    func invalidateAll() {
        cancelPrewarm()
        entries.removeAll(keepingCapacity: true)
        imageStoreVersion &+= 1
    }

    /// Trims cached Retina page bitmaps down to the `keepCount` most recently used entries
    /// (typically called when the panel collapses to idle) so memory returns promptly without
    /// dropping the current page and immediate swipe neighbors.
    func trimForIdle(keepCount: Int = 4) {
        cancelPrewarm()
        let limit = max(0, keepCount)
        guard entries.count > limit else { return }
        let overflow = entries.count - limit
        let oldestKeys = entries.values
            .sorted { $0.lastAccessTick < $1.lastAccessTick }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            entries.removeValue(forKey: key)
        }
    }

    func cancelPrewarm() {
        for timer in prewarmTimers {
            timer.invalidate()
        }
        prewarmTimers.removeAll(keepingCapacity: true)
    }

    func cachedSnapshot(for key: NotePageSnapshotKey) -> NSImage? {
        guard var entry = entries[key] else { return nil }
        accessTick &+= 1
        entry.lastAccessTick = accessTick
        entries[key] = entry
        return entry.image
    }

    func storeSnapshot(_ image: NSImage, for key: NotePageSnapshotKey) {
        accessTick &+= 1
        entries[key] = CacheEntry(key: key, image: image, lastAccessTick: accessTick)
        evictIfNeeded()
    }

    func makeKey(
        for page: NotebookPage,
        store: NoteStore,
        settingsStore: AppSettingsStore,
        drawerState: DrawerState,
        editorInteractionState: EditorInteractionState,
        size: CGSize,
        scale: CGFloat
    ) -> NotePageSnapshotKey {
        let effectiveScale = max(1, scale)
        let widthPx = max(1, Int((size.width * effectiveScale).rounded()))
        let heightPx = max(1, Int((size.height * effectiveScale).rounded()))
        let scaleBucket = Int((effectiveScale * 100).rounded())
        let scrollY: CGFloat
        let fingerprint: Int
        let selectionLoc: Int
        let selectionLen: Int
        switch page {
        case .note(let id):
            scrollY = editorInteractionState.savedScrollY(for: id)
            let range = store.selectionRange(for: id)
            selectionLoc = range.location
            selectionLen = range.length
            let text = store.tabs.first(where: { $0.id == id })?.text ?? ""
            var hasher = Hasher()
            hasher.combine(text)
            fingerprint = hasher.finalize()
        }

        return NotePageSnapshotKey(
            page: page,
            contentFingerprint: fingerprint,
            widthPx: widthPx,
            heightPx: heightPx,
            scaleBucket: scaleBucket,
            theme: settingsStore.theme,
            fontStyle: settingsStore.editorFontStyle,
            language: settingsStore.language,
            isPinned: drawerState.isPinned,
            scrollYBucket: Int(scrollY.rounded()),
            selectionLocation: selectionLoc,
            selectionLength: selectionLen,
            imageStoreVersion: imageStoreVersion
        )
    }

    func snapshot(
        for page: NotebookPage,
        store: NoteStore,
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        drawerState: DrawerState,
        editorInteractionState: EditorInteractionState,
        size: CGSize,
        scale: CGFloat
    ) -> NSImage? {
        guard size.width > 1, size.height > 1 else { return nil }
        let key = makeKey(
            for: page,
            store: store,
            settingsStore: settingsStore,
            drawerState: drawerState,
            editorInteractionState: editorInteractionState,
            size: size,
            scale: scale
        )
        if let hit = cachedSnapshot(for: key) {
            return hit
        }

        let rendered: NSImage?
        switch page {
        case .note(let id):
            rendered = renderNoteSnapshot(
                id: id,
                store: store,
                settingsStore: settingsStore,
                imageStore: imageStore,
                isPinned: drawerState.isPinned,
                scrollY: editorInteractionState.savedScrollY(for: id),
                size: size,
                scale: scale
            )
        }

        if let rendered {
            storeSnapshot(rendered, for: key)
        }
        return rendered
    }

    /// Pre-warms only the immediate left and right neighbors (`currentIndex - 1` and `currentIndex + 1`)
    /// across separate idle turns so even with 200+ notes, work stays O(1) and the first swipe has
    /// zero rendering latency.
    func schedulePrewarmNeighbors(
        currentIndex: Int,
        store: NoteStore,
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        drawerState: DrawerState,
        editorInteractionState: EditorInteractionState,
        sizeProvider: @escaping @MainActor @Sendable () -> CGSize,
        scaleProvider: @escaping @MainActor @Sendable () -> CGFloat,
        canPrewarm: @escaping @MainActor @Sendable () -> Bool
    ) {
        cancelPrewarm()
        let neighbors = [
            NotebookPage.neighbor(from: currentIndex, delta: 1, tabs: store.tabs),
            NotebookPage.neighbor(from: currentIndex, delta: -1, tabs: store.tabs)
        ].compactMap { $0 }

        for (idx, page) in neighbors.enumerated() {
            let delay: TimeInterval = 0.04 + TimeInterval(idx) * 0.05
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self, weak store, weak settingsStore, weak drawerState, weak editorInteractionState] _ in
                MainActor.assumeIsolated {
                    guard let self, let store, let settingsStore, let drawerState, let editorInteractionState else {
                        return
                    }
                    guard canPrewarm() else { return }
                    let size = sizeProvider()
                    guard size.width > 1, size.height > 1 else { return }
                    let scale = max(1, scaleProvider())
                    _ = self.snapshot(
                        for: page,
                        store: store,
                        settingsStore: settingsStore,
                        imageStore: imageStore,
                        drawerState: drawerState,
                        editorInteractionState: editorInteractionState,
                        size: size,
                        scale: scale
                    )
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            prewarmTimers.append(timer)
        }
    }

    /// Captures a specific sub-rect of `view` into an explicit Retina `NSImage`.
    static func captureLiveView(
        _ view: NSView,
        rect: NSRect? = nil,
        size: CGSize,
        scale: CGFloat,
        appearance: NSAppearance?
    ) -> NSImage? {
        guard size.width > 1, size.height > 1, view.bounds.width > 1, view.bounds.height > 1 else {
            return nil
        }
        let targetRect = rect ?? NSRect(origin: .zero, size: view.bounds.size)
        guard targetRect.width > 1, targetRect.height > 1 else { return nil }
        let effectiveScale = max(1, scale)
        let pxW = max(1, Int((size.width * effectiveScale).rounded()))
        let pxH = max(1, Int((size.height * effectiveScale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = size

        let captureWork = {
            view.layoutSubtreeIfNeeded()
            view.cacheDisplay(in: targetRect, to: rep)
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(captureWork)
        } else {
            captureWork()
        }

        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    // MARK: - Private Renderers

    private func renderNoteSnapshot(
        id: UUID,
        store: NoteStore,
        settingsStore: AppSettingsStore,
        imageStore: LocalImageStore,
        isPinned: Bool,
        scrollY: CGFloat,
        size: CGSize,
        scale: CGFloat
    ) -> NSImage? {
        let text = store.tabs.first(where: { $0.id == id })?.text ?? ""
        let theme = settingsStore.theme
        let language = settingsStore.language
        let verticalInset = NoteTextInsets.vertical(isPinned: isPinned)
        let config = WarmInkEditorConfigCache.configuration(
            language: language,
            theme: theme,
            editorWidth: size.width,
            verticalInset: verticalInset,
            imageStore: imageStore
        )
        let resolvedFont = EditorFontResolver.resolve(style: settingsStore.editorFontStyle)
        let appearance = NSAppearance(named: theme.appearanceName)

        let placeholder: (text: String, font: NSFont, color: NSColor, horizontalInset: CGFloat, verticalInset: CGFloat)?
        if text.isEmpty {
            let placeholderSize: CGFloat = resolvedFont.isHandwrittenActive ? resolvedFont.fontSize : 14.5
            let nsFont = NSFont(name: resolvedFont.fontName, size: placeholderSize) ?? NSFont.systemFont(ofSize: placeholderSize)
            placeholder = (
                text: AppStrings(language: language).startTypingPlaceholder,
                font: nsFont,
                color: NSColor(theme.palette.placeholderText),
                horizontalInset: NoteTextInsets.horizontal - 1,
                verticalInset: verticalInset
            )
        } else {
            placeholder = nil
        }

        return markdownRenderer.renderSnapshot(
            text: text,
            documentId: id.uuidString,
            configuration: config,
            fontName: resolvedFont.fontName,
            fontSize: resolvedFont.fontSize,
            size: size,
            scale: scale,
            appearance: appearance,
            scrollY: scrollY,
            selectedRange: store.selectionRange(for: id),
            placeholder: placeholder
        )
    }

    private func evictIfNeeded() {
        guard entries.count > Self.maxEntries else { return }
        let overflow = entries.count - Self.maxEntries
        let oldestKeys = entries.values
            .sorted { $0.lastAccessTick < $1.lastAccessTick }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            entries.removeValue(forKey: key)
        }
    }

    static func firstScrollView(in root: NSView) -> NSScrollView? {
        if let scroll = root as? NSScrollView { return scroll }
        for subview in root.subviews {
            if let match = firstScrollView(in: subview) {
                return match
            }
        }
        return nil
    }
}

import AppKit
import SleepGuardCore
import SwiftUI
import Testing
@testable import NotchNotes

@MainActor
private final class PrintSnapshotSleepGuardStub: SystemSleepGuardControlling {
    var setupRegistration: SleepHelperRegistration? { nil }
    func prepareRegistration() async throws {}
    var onUnexpectedStop: ((SleepGuardFailure?) -> Void)?
    var requiresApproval = false
    var isRunning = false
    func start() throws {}
    func waitUntilReady() async throws {}
    func requestStop() {}
    func resetSleepIfNeeded(includingLegacyState: Bool) async -> Bool { true }
}

private final class PrintSnapshotLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

/// Offscreen acceptance screenshots for Print-Share + Pin-to-Desktop.
/// Run with:
///   NOTCH_PRINT_SHARE_RENDER_DIR=/tmp/print-snapshots DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --filter PrintShareRenderSnapshots
@Suite(.serialized)
@MainActor
struct PrintShareRenderSnapshots {
    nonisolated private static let outputDirectory = ProcessInfo.processInfo.environment["NOTCH_PRINT_SHARE_RENDER_DIR"]

    private static let fixedDate = Date(timeIntervalSince1970: 1_798_092_300) // 2026.12.24 14:05 (+08)

    private static let campingMarkdown = """
    # 周末露营清单
    - [x] 帐篷和地钉
    - [x] 炉头、气罐
    - [ ] 冰袋提前一晚冻上
    - [ ] 驱蚊液、头灯

    周六 9 点出发，东西先放后备箱左边，到了先搭帐篷再生火。
    """

    private static let longMarkdown: String = {
        var lines = [
            "# 产品评审与迭代备忘",
            "> 先把核心体验做扎实，再慢慢加细节，别把界面堆复杂。",
            "## 一、本周必须收尾"
        ]
        for i in 1...16 {
            let mark = i <= 6 ? "x" : " "
            lines.append("- [\(mark)] 第 \(i) 项：核对吐纸分享节奏、**纸样边距**与 ~~旧交互~~ 清理")
        }
        lines.append("## 二、下周排期参考")
        for i in 1...12 {
            lines.append("\(i). 确认第 \(i) 个边界场景（含双屏、无刘海屏与 [参考文档](https://example.com)）")
        }
        lines.append("---")
        lines.append("```swift\nlet scale: CGFloat = 2.0\nprint(\"full length\")\n```")
        lines.append("最后一段补充：确保超长笔记导出 2x 图片时从头到尾完整渲染，不出现截断或黑边。")
        return lines.joined(separator: "\n")
    }()

    private func makePhotoPNG() throws -> Data {
        let w = 440, h = 240
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: w,
            pixelsHigh: h,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        // Warm sunset camping illustration
        let sky = NSGradient(starting: NSColor(hex: 0x3A5468), ending: NSColor(hex: 0xE2A76F))
        sky?.draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: 90)
        NSColor(hex: 0xF7DFA8).setFill()
        NSBezierPath(ovalIn: NSRect(x: 310, y: 148, width: 56, height: 56)).fill()
        // Mountain & meadow
        let hills = NSBezierPath()
        hills.move(to: NSPoint(x: 0, y: 0))
        hills.line(to: NSPoint(x: 0, y: 92))
        hills.line(to: NSPoint(x: 130, y: 142))
        hills.line(to: NSPoint(x: 265, y: 84))
        hills.line(to: NSPoint(x: 375, y: 122))
        hills.line(to: NSPoint(x: w, y: 76))
        hills.line(to: NSPoint(x: w, y: 0))
        hills.close()
        NSColor(hex: 0x2F4A42).setFill()
        hills.fill()
        // Tent triangle
        let tent = NSBezierPath()
        tent.move(to: NSPoint(x: 146, y: 40))
        tent.line(to: NSPoint(x: 206, y: 118))
        tent.line(to: NSPoint(x: 266, y: 40))
        tent.close()
        NSColor(hex: 0xE8B968).setFill()
        tent.fill()
        let door = NSBezierPath()
        door.move(to: NSPoint(x: 186, y: 40))
        door.line(to: NSPoint(x: 206, y: 84))
        door.line(to: NSPoint(x: 226, y: 40))
        door.close()
        NSColor(hex: 0x4A3A28).setFill()
        door.fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    /// Uses SwiftUI ImageRenderer (2x) for pure SwiftUI scenes so shadow Y offsets
    /// match real WindowServer compositing (AppKit cacheDisplay inverts SwiftUI shadow Y).
    private func renderSwiftUISnapshot<V: View>(
        _ view: V,
        size: CGSize,
        name: String,
        in directory: String
    ) throws {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2.0
        renderer.proposedSize = ProposedViewSize(size)
        let cgImage = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    private func renderViewSnapshot<V: View>(
        _ view: V,
        size: CGSize,
        name: String,
        in directory: String,
        appearance: NSAppearance.Name = .aqua
    ) throws {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        defer { window.contentView = nil }

        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    private var desktopBackdrop: some View {
        LinearGradient(
            stops: [
                .init(color: Color(hex: 0x9FB2C4), location: 0),
                .init(color: Color(hex: 0xC3CCD2), location: 0.48),
                .init(color: Color(hex: 0xD6CFC2), location: 1)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func renderToolbarPanel(
        name: String,
        directory: String,
        mode: AppearanceMode,
        text: String
    ) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrintToolbarSnap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "NotchNotesTests.PrintToolbarSnap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = NoteStore(defaults: defaults, archiveURL: dir.appendingPathComponent("notes.json"))
        store.updateText(text)
        let settings = AppSettingsStore(
            defaults: defaults,
            systemSleepGuard: PrintSnapshotSleepGuardStub(),
            sleepDisabledState: { false },
            launchAtLoginController: PrintSnapshotLaunchAtLoginStub(),
            systemAppearanceIsDark: mode == .dark
        )
        settings.language = .chinese
        settings.appearanceMode = mode

        let layout = NotchGeometry.layout(
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            measuredNotchSize: NSSize(width: 185, height: 32)
        )
        let drawer = DrawerState()
        drawer.isExpanded = true
        drawer.revealProgress = 1

        let panelSize = layout.expandedSize
        let notebook = NotebookView(
            store: store,
            settingsStore: settings,
            imageStore: LocalImageStore(baseDirectoryURL: dir),
            fileShelfStore: FileShelfStore(defaults: defaults),
            workspaceState: NotebookWorkspaceState(),
            drawerState: drawer,
            editorInteractionState: EditorInteractionState(),
            slashSession: SlashCommandSession(),
            layout: layout
        )
        .frame(width: panelSize.width, height: panelSize.height)

        let canvas = CGSize(width: panelSize.width + 120, height: panelSize.height + 70)
        let root = ZStack(alignment: .top) {
            desktopBackdrop
            Color.black.frame(height: layout.compactSize.height)
            notebook.shadow(color: Color.black.opacity(mode == .dark ? 0.40 : 0.20), radius: 16, y: 8)
        }
        .frame(width: canvas.width, height: canvas.height)

        try renderViewSnapshot(root, size: canvas, name: name, in: directory, appearance: settings.theme.appearanceName)
    }

    private func renderPrintStage(
        name: String,
        directory: String,
        hasPhysicalNotch: Bool,
        style: PaperStyle,
        snapshot: PaperSnapshot,
        imageResolver: @escaping (PaperImageReference) -> NSImage? = { _ in nil }
    ) throws {
        let canvas = CGSize(width: 680, height: 620)
        let strings = AppStrings(language: .chinese)
        let slotWidth: CGFloat = hasPhysicalNotch ? 185 : 0
        let slotHeight: CGFloat = hasPhysicalNotch ? 32 : 0

        let root = ZStack(alignment: .top) {
            desktopBackdrop

            // Simulated macOS menu bar
            HStack {
                HStack(spacing: 12) {
                    Text("Finder").fontWeight(.semibold)
                    Text("文件")
                }
                Spacer()
                Text("14:05")
            }
            .font(.system(size: 12))
            .foregroundStyle(Color(hex: 0x2B2722))
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(Color.white.opacity(0.50))

            if hasPhysicalNotch {
                UnevenRoundedRectangle(bottomLeadingRadius: 11, bottomTrailingRadius: 11)
                    .fill(Color.black)
                    .frame(width: slotWidth, height: slotHeight)
            }

            PaperSheetView(snapshot: snapshot, width: 270, imageResolver: imageResolver)
                .shadow(color: Color(hex: 0x281E0F).opacity(0.18), radius: 1, y: 1)
                .shadow(color: Color(hex: 0x281E0F).opacity(0.24), radius: 14, y: 10)
                .rotationEffect(.degrees(-1.6), anchor: .top)
                .padding(.top, hasPhysicalNotch ? 72 : 54)

            VStack {
                Spacer()
                PrintActionBarView(
                    selectedStyle: style,
                    strings: strings,
                    onCopy: {},
                    onShare: {},
                    onPin: {},
                    onSelectStyle: { _ in },
                    onClose: {}
                )
                .padding(.bottom, 22)
            }
        }
        .frame(width: canvas.width, height: canvas.height)

        try renderSwiftUISnapshot(root, size: canvas, name: name, in: directory)
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderAllPrintShareSnapshots() throws {
        guard let directory = Self.outputDirectory else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

        // 1-3. Three paper styles (2x full export PNG — exact output copied/shared to WeChat)
        for (idx, style, label) in [(1, PaperStyle.receipt, "小票"), (2, PaperStyle.warm, "暖纸"), (3, PaperStyle.ink, "夜墨")] {
            let snapshot = PaperSnapshot(markdown: Self.campingMarkdown, createdAt: Self.fixedDate, style: style)
            let export = try #require(PrintPaperExporter.renderExport(snapshot: snapshot))
            try export.pngData.write(
                to: URL(fileURLWithPath: directory).appendingPathComponent(String(format: "%02d-纸样-%@-2x导出.png", idx, label))
            )
        }

        // 4. Long note 2x untruncated export
        let longSnapshot = PaperSnapshot(markdown: Self.longMarkdown, createdAt: Self.fixedDate, style: .receipt)
        let longExport = try #require(PrintPaperExporter.renderExport(snapshot: longSnapshot))
        try longExport.pngData.write(
            to: URL(fileURLWithPath: directory).appendingPathComponent("04-长笔记-小票-2x整篇导出.png")
        )

        // 5. Note with embedded image, todos, bold, strikethrough, quote, link
        let imgDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrintImgSnap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imgDir) }

        let imageStore = LocalImageStore(baseDirectoryURL: imgDir)
        let photoToken = try #require(imageStore.saveImageData(try makePhotoPNG(), name: "camping-sunset"))
        let richMarkdown = """
        # 营地踩点记录
        > 湖边草地平整，下午五点光线最柔和。
        - [x] **主帐篷**与风绳
        - [x] ~~旧瓦斯炉~~ 换成卡式炉
        - [ ] 带相机与[路线链接](https://example.com)
        \(photoToken)
        傍晚气温降得快，记得多带一件外套。
        """
        let richSnapshot = PaperSnapshot(markdown: richMarkdown, createdAt: Self.fixedDate, style: .warm)
        let resolver = PrintPaperExporter.imageResolver(imageStore: imageStore)
        let richExport = try #require(PrintPaperExporter.renderExport(snapshot: richSnapshot, imageResolver: resolver))
        try richExport.pngData.write(
            to: URL(fileURLWithPath: directory).appendingPathComponent("05-含图片和待办-暖纸-2x导出.png")
        )

        // 6. Notched screen print preview stage (settled + action bar)
        try renderPrintStage(
            name: "06-吐纸预览-刘海屏-小票与操作条",
            directory: directory,
            hasPhysicalNotch: true,
            style: .receipt,
            snapshot: PaperSnapshot(markdown: Self.campingMarkdown, createdAt: Self.fixedDate, style: .receipt)
        )

        // 7. No-notch screen print preview stage (slim top-center slot)
        try renderPrintStage(
            name: "07-吐纸预览-无刘海屏-顶边正中",
            directory: directory,
            hasPhysicalNotch: false,
            style: .warm,
            snapshot: PaperSnapshot(markdown: Self.campingMarkdown, createdAt: Self.fixedDate, style: .warm)
        )

        // 8-10. Toolbar share icon in dark theme, light theme, and empty note disabled state
        try renderToolbarPanel(name: "08-工具栏-深色主题-分享按钮", directory: directory, mode: .dark, text: Self.campingMarkdown)
        try renderToolbarPanel(name: "09-工具栏-浅色主题-分享按钮", directory: directory, mode: .light, text: Self.campingMarkdown)
        try renderToolbarPanel(name: "10-工具栏-空笔记-分享禁用", directory: directory, mode: .light, text: "")

        // 11. Desktop with multiple pinned papers (receipt, warm with image, ink with hover ×)
        let pinnedScene = ZStack {
            desktopBackdrop
            HStack(alignment: .top, spacing: 28) {
                PaperSheetView(
                    snapshot: PaperSnapshot(markdown: Self.campingMarkdown, createdAt: Self.fixedDate, style: .receipt),
                    width: 244
                )
                .shadow(color: Color(hex: 0x281E0F).opacity(0.24), radius: 12, y: 8)
                .rotationEffect(.degrees(-1.4))

                ZStack(alignment: .topTrailing) {
                    PaperSheetView(snapshot: richSnapshot, width: 244, imageResolver: resolver)
                        .shadow(color: Color(hex: 0x281E0F).opacity(0.24), radius: 12, y: 8)
                    Text("×")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Color(hex: 0x2A2723), in: Circle())
                        .shadow(color: Color.black.opacity(0.25), radius: 4, y: 2)
                        .offset(x: 9, y: -9)
                }
                .rotationEffect(.degrees(1.4))
                .padding(.top, 26)

                PaperSheetView(
                    snapshot: PaperSnapshot(
                        markdown: "# 晚间复盘\n- [x] 完成吐纸动画\n- [ ] 陪女儿读两本绘本\n\n保持节奏，不贪多。",
                        createdAt: Self.fixedDate,
                        style: .ink
                    ),
                    width: 244
                )
                .shadow(color: Color(hex: 0x281E0F).opacity(0.28), radius: 12, y: 8)
                .rotationEffect(.degrees(-1.1))
                .padding(.top, 12)
            }
            .padding(36)
        }
        .frame(width: 880, height: 540)
        try renderSwiftUISnapshot(pinnedScene, size: CGSize(width: 880, height: 540), name: "11-钉在桌面-多张纸样示意", in: directory)
    }
}

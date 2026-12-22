import AppKit
import Combine
import SwiftUI

extension FocusTimer {
    nonisolated static let focusColor = Color(red: 0.93, green: 0.38, blue: 0.30)
    nonisolated static let restColor = Color.mint

    /// Timer tint on the black notch.
    var color: Color { color(in: .dark) }

    /// Timer tint on a panel surface of the given theme.
    func color(in palette: NotchVisualPalette) -> Color {
        palette.timerTint(paused: paused, resting: resting)
    }

    func label(_ strings: AppStrings) -> String {
        if finished { return strings.focusDone }
        if paused { return strings.focusPause }
        return resting ? strings.focusBreak : title
    }
}

struct FocusNotch: View {
    @ObservedObject var timer: FocusTimer
    let settings: AppSettingsStore
    let notch: NSSize

    var body: some View {
        if timer.active {
            let color = timer.color
            let cornerRadius = min(13, notch.height / 2)
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(color.opacity(0.25), lineWidth: 2)
                        Circle().trim(from: 0, to: timer.progress)
                            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        if timer.paused {
                            Image(systemName: "pause.fill").font(.system(size: 6))
                        }
                    }
                    .frame(width: 13, height: 13)
                    Text(timer.clock).monospacedDigit().minimumScaleFactor(0.7)
                }
                .frame(width: 80)
                Color.clear.frame(width: notch.width + 8)
                Text(timer.label(settings.strings)).frame(width: 80, alignment: .leading)
            }
            .font(.system(size: 13, weight: .bold))
            .lineLimit(1)
            .foregroundStyle(color)
            .frame(width: notch.width + 2 * FocusTimer.wingWidth, height: notch.height)
            .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: cornerRadius, bottomTrailingRadius: cornerRadius))
        }
    }
}

/// Bottom-bar control: one click starts a 25-minute focus; while running it opens a short menu.
struct FocusMenu: View {
    @ObservedObject var timer: FocusTimer
    let settings: AppSettingsStore
    @ObservedObject var store: NoteStore
    let editor: EditorInteractionState
    @Environment(\.notchPalette) private var palette

    private var strings: AppStrings { settings.strings }
    /// The open todo under the cursor, otherwise the note title.
    private var subject: String {
        let range = editor.currentSelectionRange() ?? store.selectionRange(for: store.activeTabID)
        return FocusTimer.task(in: store.text, at: range.location)
            ?? store.title(for: store.activeTabID, language: settings.language)
    }

    var body: some View {
        Group {
            if timer.active {
                Menu {
                    Text(timer.title)
                    if timer.canCompleteTask {
                        Button {
                            timer.completeTask()
                        } label: {
                            Label(strings.focusCompleteTask, systemImage: "checkmark.circle")
                        }
                    }
                    if !timer.resting {
                        Button(timer.paused ? strings.focusResume : strings.focusPause) { timer.togglePause() }
                    }
                    Divider()
                    Button(strings.focusStop) { timer.stop() }
                } label: {
                    icon
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                // AppKit menu buttons impose their own label tint.
                .opacity(0.01)
                .overlay { icon.fixedSize().allowsHitTesting(false).accessibilityHidden(true) }
            } else {
                Button {
                    timer.start(title: subject, noteID: store.activeTabID)
                } label: {
                    icon
                }
                .buttonStyle(.plain)
            }
        }
        .fixedSize()
        .help(timer.active ? timer.title : strings.startFocus + " · " + strings.minutes(FocusTimer.focusMinutes))
        .accessibilityLabel(strings.focus + (timer.active ? " " + timer.clock : ""))
    }

    private var icon: some View {
        HStack(spacing: 4) {
            Image(systemName: timer.paused ? "pause.circle" : timer.resting ? "cup.and.saucer" : "timer")
                .font(.system(size: 14, weight: .medium))
            if timer.active {
                Text(timer.clock)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
            }
        }
        .foregroundStyle(timer.active ? timer.color(in: palette) : palette.foreground(0.76))
        .drawingGroup()
        .padding(.horizontal, 6)
        .frame(height: 26)
        .contentShape(Rectangle())
    }
}

// MARK: - Start banner and full-screen rest

/// Announces each focus round in the middle of the screen and covers every screen during rest.
@MainActor
final class FocusOverlayController {
    private let timer: FocusTimer
    private let strings: () -> AppStrings
    private var cancellables = Set<AnyCancellable>()
    private var banner: NSPanel?
    private var restWindows: [NSWindow] = []
    private var previousApp: NSRunningApplication?

    init(timer: FocusTimer, strings: @escaping () -> AppStrings) {
        self.timer = timer
        self.strings = strings
        // @Published fires before the value lands, so act on the next turn of the run loop.
        timer.$focusStarts.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.showBanner() }
            .store(in: &cancellables)
        Publishers.CombineLatest(timer.$active, timer.$resting)
            .map { $0 && $1 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] resting in resting ? self?.showRest() : self?.hideRest() }
            .store(in: &cancellables)
    }

    private static var pointerScreen: NSScreen? {
        NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    private func showBanner() {
        guard timer.active, !timer.resting, let screen = Self.pointerScreen else { return }
        banner?.orderOut(nil)
        let size = NSSize(width: 380, height: 180)
        let panel = NSPanel(
            contentRect: NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2,
                                width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: FocusStartBanner(title: timer.title, strings: strings()))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        banner = panel
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak panel] in
            guard let panel else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; panel.animator().alphaValue = 0 }) {
                panel.orderOut(nil)
                if self?.banner === panel { self?.banner = nil }
            }
        }
    }

    private func showRest() {
        guard restWindows.isEmpty else { return }
        banner?.orderOut(nil)
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        let keyScreen = Self.pointerScreen
        for screen in NSScreen.screens {
            let window = RestWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.contentView = NSHostingView(rootView: RestOverlayView(timer: timer, strings: strings()))
            window.setFrame(screen.frame, display: false)
            window.alphaValue = 0
            if screen == keyScreen { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
            restWindows.append(window)
        }
        // Take the keyboard too, so typing can't carry on underneath.
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.5
            restWindows.forEach { $0.animator().alphaValue = 1 }
        }
    }

    private func hideRest() {
        guard !restWindows.isEmpty else { return }
        let windows = restWindows
        restWindows = []
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            windows.forEach { $0.animator().alphaValue = 0 }
        }) {
            windows.forEach { $0.orderOut(nil) }
        }
        previousApp?.activate()
        previousApp = nil
    }
}

/// Swallows Escape and stray keys so the rest can't be dismissed by accident.
private final class RestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) {}
    override func keyDown(with event: NSEvent) {}
}

private struct FocusStartBanner: View {
    let title: String
    let strings: AppStrings

    var body: some View {
        VStack(spacing: 10) {
            Text(FocusTimer.tomato).font(.system(size: 46))
            Text(strings.startFocus + " · " + strings.minutes(FocusTimer.focusMinutes))
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(FocusTimer.focusColor.opacity(0.6), lineWidth: 1.5)
        }
    }
}

private struct RestOverlayView: View {
    @ObservedObject var timer: FocusTimer
    let strings: AppStrings

    var body: some View {
        ZStack {
            Color.black.opacity(0.88)
            VStack(spacing: 0) {
                Text(String(repeating: FocusTimer.tomato, count: min(max(timer.rounds, 1), 8)))
                    .font(.system(size: 30))
                if !timer.title.isEmpty {
                    Text(timer.title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .padding(.top, 10)
                }
                Text(timer.finished ? strings.focusDone : strings.focusRestTitle)
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.top, 36)
                if timer.finished {
                    Text(strings.focusRestOverHint)
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.top, 14)
                    HStack(spacing: 14) {
                        Button(strings.focusLater) { timer.stop() }
                            .buttonStyle(RestButtonStyle(filled: false))
                        Button(strings.focusAgain) { timer.repeatFocus() }
                            .buttonStyle(RestButtonStyle(filled: true))
                            .keyboardShortcut(.defaultAction)
                    }
                    .padding(.top, 48)
                } else {
                    Text(timer.clock)
                        .font(.system(size: 120, weight: .light).monospacedDigit())
                        .foregroundStyle(FocusTimer.restColor)
                        .padding(.top, 10)
                    Text(strings.focusRestHint)
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.6))
                    HoldToSkipButton(title: strings.focusHoldToSkip) { timer.stop() }
                        .padding(.top, 64)
                }
            }
            .padding(40)
        }
        .ignoresSafeArea()
    }
}

private struct RestButtonStyle: ButtonStyle {
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(filled ? .white : .white.opacity(0.75))
            .padding(.horizontal, 26)
            .frame(height: 44)
            .background(filled ? FocusTimer.focusColor : .white.opacity(0.08), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(filled ? 0 : 0.25)) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

/// Only a deliberate 1.5-second press skips the rest.
private struct HoldToSkipButton: View {
    let title: String
    let action: () -> Void
    @State private var progress: CGFloat = 0

    var body: some View {
        Text(title)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white.opacity(0.5))
            .padding(.horizontal, 20)
            .frame(height: 34)
            .background(alignment: .leading) {
                GeometryReader { proxy in
                    Rectangle().fill(.white.opacity(0.16)).frame(width: proxy.size.width * progress)
                }
            }
            .clipShape(Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.22)) }
            .contentShape(Capsule())
            .onLongPressGesture(minimumDuration: 1.5, maximumDistance: 40) {
                action()
            } onPressingChanged: { pressing in
                withAnimation(pressing ? .linear(duration: 1.5) : .easeOut(duration: 0.2)) {
                    progress = pressing ? 1 : 0
                }
            }
    }
}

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
        if paused { return strings.focusPaused }
        return resting ? strings.focusBreak : strings.focusRunning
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
                        Circle().stroke(color.opacity(0.24), lineWidth: 2)
                        Circle().trim(from: 0, to: timer.progress)
                            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        if timer.paused {
                            Image(systemName: "pause.fill").font(.system(size: 6, weight: .bold))
                        }
                    }
                    .frame(width: 13, height: 13)
                    Text(timer.clock)
                        .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                        .minimumScaleFactor(0.7)
                }
                .frame(width: 80)
                Color.clear.frame(width: notch.width + 8)
                Text(timer.label(settings.strings))
                    .font(.system(size: 11.5, weight: .semibold))
                    .opacity(0.86)
                    .frame(width: 80, alignment: .center)
            }
            .lineLimit(1)
            .foregroundStyle(color)
            .frame(width: notch.width + 2 * FocusTimer.wingWidth, height: notch.height)
            .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: cornerRadius, bottomTrailingRadius: cornerRadius))
        }
    }
}

/// Bottom-bar control:
/// - Idle: timer icon starts immediately (default 25 min); adjacent small number selects 15 / 25 / 45.
/// - Active: frameless progress ring + remaining time (click toggles pause/resume) + faint × (two-step stop confirmation).
struct FocusMenu: View {
    @ObservedObject var timer: FocusTimer
    @ObservedObject var settings: AppSettingsStore
    var drawerWidth: CGFloat = 480
    var isPinned: Bool = false

    @Environment(\.notchPalette) private var palette
    @Environment(\.toolbarPreviewHoverTarget) private var previewHoverTarget
    @State private var isHoveringStart = false
    @State private var isHoveringDuration = false
    @State private var isHoveringLive = false
    @State private var isHoveringToggle = false
    @State private var isHoveringStop = false

    private var strings: AppStrings { settings.strings }

    private var isCompactWidth: Bool {
        drawerWidth <= (isPinned ? 415 : 395)
    }

    private var isTightConfirmWidth: Bool {
        drawerWidth < (isPinned ? 450 : 425)
    }

    var body: some View {
        Group {
            if !timer.active {
                idleControl
            } else if timer.resting {
                restingControl
            } else {
                liveControl
            }
        }
        .fixedSize()
    }

    // MARK: - Idle

    private var idleControl: some View {
        let startHovered = isHoveringStart || previewHoverTarget == .focusStart
        return HStack(spacing: 0) {
            Button {
                timer.selectDuration(settings.focusMinutes)
                timer.start()
            } label: {
                Image(systemName: "timer")
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: RightToolbarIconMetrics.focusIdleFontSize, weight: RightToolbarIconMetrics.iconWeight))
                    .foregroundStyle(
                        palette.foreground(
                            startHovered
                                ? RightToolbarIconMetrics.hoverForegroundOpacity
                                : RightToolbarIconMetrics.restingForegroundOpacity
                        )
                    )
                    .drawingGroup()
                    .frame(
                        width: RightToolbarIconMetrics.buttonWidth(compact: isCompactWidth),
                        height: RightToolbarIconMetrics.buttonSize
                    )
                    .background(
                        RoundedRectangle(cornerRadius: RightToolbarIconMetrics.cornerRadius, style: .continuous)
                            .fill(startHovered ? palette.ink.opacity(RightToolbarIconMetrics.hoverBackgroundOpacity) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringStart = $0 }
            .pointingHandCursor()
            .contextMenu {
                durationMenuItems
            }
            .help(strings.startFocus + " · " + strings.minutes(settings.focusMinutes))
            .accessibilityLabel(strings.startFocus + " " + strings.minutes(settings.focusMinutes))

            durationPillLabel
                .overlay {
                    Menu {
                        durationMenuItems
                    } label: {
                        Color.clear
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .opacity(0.01)
                }
                .onHover { isHoveringDuration = $0 }
                .pointingHandCursor()
                .help(strings.focusDurationHelp)
                .accessibilityLabel(strings.focusDurationHelp + " " + strings.minutes(settings.focusMinutes))
        }
        .frame(height: RightToolbarIconMetrics.buttonSize)
    }

    private var durationPillLabel: some View {
        HStack(spacing: 1) {
            Text("\(settings.focusMinutes)")
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            Image(systemName: "chevron.down")
                .font(.system(size: 6.5, weight: .bold))
                .opacity(0.70)
        }
        .foregroundStyle(
            palette.foreground(
                isHoveringDuration
                    ? RightToolbarIconMetrics.hoverForegroundOpacity
                    : 0.62
            )
        )
        .padding(.leading, 1)
        .padding(.trailing, isCompactWidth ? 2 : 4)
        .frame(height: RightToolbarIconMetrics.buttonSize)
        .background(
            RoundedRectangle(cornerRadius: RightToolbarIconMetrics.cornerRadius, style: .continuous)
                .fill(isHoveringDuration ? palette.ink.opacity(RightToolbarIconMetrics.hoverBackgroundOpacity) : .clear)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var durationMenuItems: some View {
        ForEach(FocusTimer.durationPresets, id: \.self) { minutes in
            Button {
                settings.focusMinutes = minutes
                timer.selectDuration(minutes)
            } label: {
                if settings.focusMinutes == minutes {
                    Label(strings.minutes(minutes), systemImage: "checkmark")
                } else {
                    Text(strings.minutes(minutes))
                }
            }
        }
    }

    // MARK: - Running / Paused

    private var liveControl: some View {
        let tint = timer.color(in: palette)
        let focusTint = palette.timerTint(paused: false, resting: false)
        let hideClockForConfirm = timer.isConfirmingStop && isTightConfirmWidth
        let ringSize: CGFloat = isCompactWidth ? 10 : 12
        let clockSize: CGFloat = isCompactWidth ? 10 : 11.5

        return HStack(spacing: isCompactWidth ? 0 : 1) {
            Button {
                timer.togglePause()
            } label: {
                HStack(spacing: isCompactWidth ? 2 : 4) {
                    if timer.paused {
                        Image(systemName: "play.fill")
                            .font(.system(size: isCompactWidth ? 8 : 9, weight: .semibold))
                            .frame(width: ringSize, height: ringSize)
                    } else {
                        ZStack {
                            Circle()
                                .stroke(tint.opacity(0.24), lineWidth: isCompactWidth ? 1.6 : 1.8)
                            Circle()
                                .trim(from: 0, to: timer.progress)
                                .stroke(tint, style: StrokeStyle(lineWidth: isCompactWidth ? 1.6 : 1.8, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: ringSize, height: ringSize)
                    }

                    if !hideClockForConfirm {
                        Text(timer.clock)
                            .font(.system(size: clockSize, weight: .semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tint)
                .padding(.horizontal, isCompactWidth ? 2 : 5)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHoveringToggle ? (timer.paused ? palette.ink.opacity(0.07) : tint.opacity(0.10)) : .clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringToggle = $0 }
            .pointingHandCursor()
            .help(timer.paused ? strings.focusClickToResume : strings.focusClickToPause)
            .accessibilityLabel((timer.paused ? strings.focusResume : strings.focusPause) + " " + timer.clock)

            Button {
                timer.requestStop()
            } label: {
                Group {
                    if timer.isConfirmingStop {
                        Text(strings.focusConfirmStop)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.focusConfirmText)
                            .padding(.horizontal, isCompactWidth ? 5 : 6)
                            .frame(height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(focusTint)
                            )
                    } else {
                        Image(systemName: "xmark")
                            .font(.system(size: isCompactWidth ? 8 : 8.5, weight: .semibold))
                            .foregroundStyle(tint)
                            .opacity(isHoveringLive || isHoveringStop ? 1.0 : 0.38)
                            .frame(width: isCompactWidth ? 13 : 18, height: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isHoveringStop ? (timer.paused ? palette.ink.opacity(0.10) : tint.opacity(0.14)) : .clear)
                            )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringStop = $0 }
            .pointingHandCursor()
            .help(timer.isConfirmingStop ? strings.focusConfirmStopHelp : strings.focusStop)
            .accessibilityLabel(timer.isConfirmingStop ? strings.focusConfirmStopHelp : strings.focusStop)
        }
        .frame(height: 24)
        .onHover { isHoveringLive = $0 }
    }

    // MARK: - Resting

    private var restingControl: some View {
        let tint = timer.color(in: palette)
        return HStack(spacing: isCompactWidth ? 2 : 4) {
            Image(systemName: "cup.and.saucer")
                .font(.system(size: isCompactWidth ? 11 : 12.5, weight: .medium))
            Text(timer.clock)
                .font(.system(size: isCompactWidth ? 10 : 11.5, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, isCompactWidth ? 2 : 5)
        .frame(height: 24)
        .accessibilityLabel(strings.focusBreak + " " + timer.clock)
    }
}

// MARK: - Full-screen rest

/// Covers every screen during rest and restores the previously frontmost app when rest ends.
@MainActor
final class FocusOverlayController {
    private let timer: FocusTimer
    private let strings: () -> AppStrings
    private let allowsWindowPresentation: Bool
    private let onBeforeRest: (() -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private var restWindows: [NSWindow] = []
    private var previousApp: NSRunningApplication?
    private(set) var isShowingRest = false

    init(
        timer: FocusTimer,
        strings: @escaping () -> AppStrings,
        allowsWindowPresentation: Bool = true,
        onBeforeRest: (() -> Void)? = nil
    ) {
        self.timer = timer
        self.strings = strings
        self.allowsWindowPresentation = allowsWindowPresentation
        self.onBeforeRest = onBeforeRest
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

    private func showRest() {
        guard !isShowingRest else { return }
        isShowingRest = true
        onBeforeRest?()
        guard allowsWindowPresentation else { return }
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
        guard isShowingRest else { return }
        isShowingRest = false
        guard !restWindows.isEmpty else { return }
        let windows = restWindows
        restWindows = []
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.3
            windows.forEach { $0.animator().alphaValue = 0 }
        }) {
            MainActor.assumeIsolated {
                windows.forEach { $0.orderOut(nil) }
            }
        }
        previousApp?.activate()
        previousApp = nil
    }
}

/// Swallows Escape and stray keys so the rest can't be dismissed by accident.
final class RestWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var worksWhenModal: Bool { true }
    override func cancelOperation(_ sender: Any?) {}
    override func keyDown(with event: NSEvent) {}
}

struct RestOverlayView: View {
    @ObservedObject var timer: FocusTimer
    let strings: AppStrings

    var body: some View {
        ZStack {
            Color.black.opacity(0.88)
            VStack(spacing: 0) {
                Text(String(repeating: FocusTimer.tomato, count: min(max(timer.rounds, 1), 8)))
                    .font(.system(size: 30))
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

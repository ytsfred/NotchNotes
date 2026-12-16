import SwiftUI

extension FocusTimer {
    var color: Color {
        if finished || (!stopwatch && seconds <= 60) { return .orange }
        if resting { return .mint }
        return Color(red: 0.95, green: 0.77, blue: 0.49)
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
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(color.opacity(0.25), lineWidth: 1.8)
                        Circle().trim(from: 0, to: timer.progress)
                            .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        if timer.paused {
                            Image(systemName: "pause.fill").font(.system(size: 6))
                        }
                    }
                    .frame(width: 12, height: 12)
                    Text(timer.clock).monospacedDigit().minimumScaleFactor(0.7)
                }
                .frame(width: 80)
                Color.clear.frame(width: notch.width + 8)
                Text(timer.label(settings.strings)).frame(width: 80, alignment: .leading)
            }
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(color)
            .frame(width: notch.width + 2 * FocusTimer.wingWidth, height: notch.height)
            .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: 13, bottomTrailingRadius: 13))
            .symbolEffect(.bounce, value: timer.finished)
            .scaleEffect(timer.finished ? 1.025 : 1, anchor: .top)
            .animation(.spring(duration: 0.35, bounce: 0.6), value: timer.finished)
        }
    }
}

struct FocusMenu: View {
    @ObservedObject var timer: FocusTimer
    let settings: AppSettingsStore
    let workspace: NotebookWorkspaceState
    @ObservedObject var store: NoteStore
    let editor: EditorInteractionState

    private var strings: AppStrings { settings.strings }
    private var subject: String {
        let range = editor.currentSelectionRange() ?? store.selectionRange(for: store.activeTabID)
        return FocusTimer.subject(in: store.text, selection: range)
            ?? store.title(for: store.activeTabID, language: settings.language)
    }

    var body: some View {
        Menu {
            if timer.active {
                Text(timer.title)
                if timer.canCompleteTask(in: store) {
                    Button {
                        timer.completeTask(in: store)
                    } label: {
                        Label(strings.focusCompleteTask, systemImage: "checkmark.circle")
                    }
                }
                if timer.finished {
                    Button(strings.focusAgain) { timer.repeatFocus() }
                } else {
                    Button(timer.paused ? strings.focusResume : strings.focusPause) { timer.togglePause() }
                }
                if !timer.stopwatch {
                    Button("+ " + strings.minutes(5)) { timer.extend() }
                }
                if !timer.resting {
                    Button(strings.focusBreak + " · " + strings.minutes(5)) { timer.startBreak() }
                }
                Divider()
                Button(strings.focusStop) { timer.stop() }
            } else {
                Text(strings.startFocus + " · " + String(subject.prefix(26)))
                ForEach([25, 15, 45, 60], id: \.self) { minutes in
                    Button(strings.minutes(minutes)) { timer.start(title: subject, minutes: minutes, noteID: store.activeTabID) }
                }
                Button(strings.focusCustom) {
                    let title = subject
                    let noteID = store.activeTabID
                    SettingsDialogCoordinator.chooseFocusDuration(strings: strings, workspace: workspace) {
                        timer.start(title: title, minutes: $0, noteID: noteID)
                    }
                }
                Divider()
                Button(strings.stopwatch) { timer.start(title: subject, minutes: nil, noteID: store.activeTabID) }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: timer.finished ? "checkmark.circle.fill" : timer.paused ? "pause.circle" : timer.resting ? "cup.and.saucer" : "timer")
                    .font(.system(size: 14, weight: .medium))
                if timer.active {
                    Text(timer.finished ? strings.focusDone : timer.clock)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(timer.active ? timer.color : .white.opacity(0.76))
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(timer.active ? timer.title : strings.focus)
        .accessibilityLabel(strings.focus + (timer.active ? " " + timer.clock : ""))
    }
}

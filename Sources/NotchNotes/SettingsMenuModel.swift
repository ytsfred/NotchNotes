import AppKit
import Foundation
import NotchNotesCore

enum SettingsMenuAction: Equatable {
    case selectTriggerMode(TriggerMode)
    case selectDrawerSizePreset(DrawerSizePreset)
    case promptCustomWindowSize
    case selectDisplay(DisplaySelection)
    case revealStorageLocation
    case chooseStorageLocation
    case resetStorageLocation
    case selectAppearanceMode(AppearanceMode)
    case selectEditorFontStyle(EditorFontStyle)
    case selectLanguage(AppLanguage)
    case toggleLaunchAtLogin
    case installCLICommand
    case copyAgentSkillPrompt
    case quit
}

struct SettingsMenuOption: Identifiable, Equatable {
    let id: String
    let title: String
    let systemImage: String
    let isSelected: Bool
    let isEnabled: Bool
    let action: SettingsMenuAction?

    init(
        id: String,
        title: String,
        systemImage: String,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        action: SettingsMenuAction?
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.action = action
    }
}

struct SettingsMenuSnapshot: Equatable {
    let language: AppLanguage

    let openTriggerTitle: String
    let openTriggerHeader: String
    let triggerOptions: [SettingsMenuOption]

    let windowSizeTitle: String
    let windowSizeHeader: String
    let windowSizePresetOptions: [SettingsMenuOption]
    let customWindowSizeOption: SettingsMenuOption

    let displayTitle: String
    let displayHeader: String
    let displayOptions: [SettingsMenuOption]
    let disconnectedDisplayTitle: String?

    let storageTitle: String
    let storagePathHeader: String?
    let revealStorageOption: SettingsMenuOption
    let changeStorageOption: SettingsMenuOption
    let resetStorageOption: SettingsMenuOption

    let appearanceTitle: String
    let appearanceHeader: String
    let appearanceOptions: [SettingsMenuOption]

    let fontTitle: String
    let fontHeader: String
    let fontSystemImage: String
    let fontOptions: [SettingsMenuOption]

    let languageTitle: String
    let languageHeader: String
    let languageOptions: [SettingsMenuOption]

    let launchAtLoginOption: SettingsMenuOption
    let installCLIOption: SettingsMenuOption
    let copyAgentSkillOption: SettingsMenuOption
    let quitOption: SettingsMenuOption
}

struct SettingsMenuAlertContent: Equatable {
    let style: NSAlert.Style
    let title: String
    let message: String
}

@MainActor
enum SettingsMenuModel {
    static func snapshot(
        settingsStore: AppSettingsStore?,
        noteStore: NoteStore?,
        language: AppLanguage,
        displays: [DisplayOption]? = nil
    ) -> SettingsMenuSnapshot {
        let strings = AppStrings(language: language)
        let currentTrigger = settingsStore?.triggerMode ?? .hover
        let currentSizePreference = settingsStore?.drawerSizePreference ?? .defaultPreference
        let currentPreset = settingsStore?.drawerSizePreset ?? .medium
        let currentDisplay = settingsStore?.displaySelection ?? .followPointer
        let currentAppearance = settingsStore?.appearanceMode ?? .system
        let currentFont = settingsStore?.editorFontStyle ?? .handwritten
        let isLaunchAtLoginEnabled = settingsStore?.isLaunchAtLoginEnabled == true
        let displayList = displays ?? NotchGeometry.displayOptions(language: language)

        let triggerOptions = TriggerMode.allCases.map { mode in
            SettingsMenuOption(
                id: "trigger.\(mode.rawValue)",
                title: mode.title(for: language),
                systemImage: mode.systemImage,
                isSelected: currentTrigger == mode,
                action: .selectTriggerMode(mode)
            )
        }

        let sizePresets: [DrawerSizePreset] = [.small, .medium, .large]
        let windowSizePresetOptions = sizePresets.map { preset in
            SettingsMenuOption(
                id: "size.\(preset.rawValue)",
                title: strings.drawerSizePresetMenuItem(preset),
                systemImage: preset.systemImage,
                isSelected: currentPreset == preset,
                action: .selectDrawerSizePreset(preset)
            )
        }

        let customSizeTitle: String
        if let settingsStore, settingsStore.drawerSizePreset == .custom {
            customSizeTitle = strings.customWindowSizeActiveMenuItem(
                width: settingsStore.customDrawerWidth,
                height: settingsStore.customDrawerHeight
            )
        } else {
            customSizeTitle = strings.customWindowSizeMenuItem
        }
        let customWindowSizeOption = SettingsMenuOption(
            id: "size.custom",
            title: customSizeTitle,
            systemImage: DrawerSizePreset.custom.systemImage,
            isSelected: currentPreset == .custom,
            action: .promptCustomWindowSize
        )

        var displayOptions: [SettingsMenuOption] = [
            SettingsMenuOption(
                id: "display.auto",
                title: strings.automaticDisplay,
                systemImage: "rectangle.on.rectangle",
                isSelected: currentDisplay == .followPointer,
                action: .selectDisplay(.followPointer)
            )
        ]
        for display in displayList {
            displayOptions.append(
                SettingsMenuOption(
                    id: "display.\(display.id)",
                    title: display.name,
                    systemImage: "display",
                    isSelected: currentDisplay == .fixed(display.id),
                    action: .selectDisplay(.fixed(display.id))
                )
            )
        }

        let selectedDisplayTitle: String
        let disconnectedDisplayTitle: String?
        switch currentDisplay {
        case .followPointer:
            selectedDisplayTitle = strings.automaticDisplay
            disconnectedDisplayTitle = nil
        case let .fixed(pinnedID):
            if let matched = displayList.first(where: { $0.id == pinnedID }) {
                selectedDisplayTitle = matched.name
                disconnectedDisplayTitle = nil
            } else {
                selectedDisplayTitle = strings.disconnectedDisplay
                disconnectedDisplayTitle = strings.disconnectedDisplay
            }
        }

        let rawStoragePath = noteStore?.displayStoragePath ?? ""
        let storagePathHeader = rawStoragePath.isEmpty
            ? nil
            : strings.storageLocationPathHeader(rawStoragePath)

        let revealStorageOption = SettingsMenuOption(
            id: "storage.reveal",
            title: strings.revealStorageInFinder,
            systemImage: "folder",
            action: .revealStorageLocation
        )
        let changeStorageOption = SettingsMenuOption(
            id: "storage.change",
            title: strings.changeStorageLocation,
            systemImage: "folder.badge.gearshape",
            action: .chooseStorageLocation
        )
        let resetStorageOption = SettingsMenuOption(
            id: "storage.reset",
            title: strings.resetStorageLocation,
            systemImage: "arrow.counterclockwise",
            isEnabled: noteStore?.isUsingCustomStorageDirectory == true,
            action: .resetStorageLocation
        )

        let appearanceOptions = AppearanceMode.allCases.map { mode in
            SettingsMenuOption(
                id: "appearance.\(mode.rawValue)",
                title: strings.appearanceModeTitle(mode),
                systemImage: mode.systemImage,
                isSelected: currentAppearance == mode,
                action: .selectAppearanceMode(mode)
            )
        }

        let fontOptions = EditorFontStyle.allCases.map { style in
            SettingsMenuOption(
                id: "font.\(style.rawValue)",
                title: strings.editorFontStyleTitle(style),
                systemImage: style.systemImage,
                isSelected: currentFont == style,
                action: .selectEditorFontStyle(style)
            )
        }

        let languageOptions = AppLanguage.allCases.map { option in
            SettingsMenuOption(
                id: "language.\(option.rawValue)",
                title: option.nativeDisplayName,
                systemImage: "globe",
                isSelected: language == option,
                action: .selectLanguage(option)
            )
        }

        return SettingsMenuSnapshot(
            language: language,
            openTriggerTitle: strings.openTriggerMenuTitle,
            openTriggerHeader: strings.openTriggerHeader(currentTrigger.title(for: language)),
            triggerOptions: triggerOptions,
            windowSizeTitle: strings.windowSizeMenuTitle,
            windowSizeHeader: strings.windowSizeHeader(strings.drawerSizeSummary(currentSizePreference)),
            windowSizePresetOptions: windowSizePresetOptions,
            customWindowSizeOption: customWindowSizeOption,
            displayTitle: strings.displayMenuTitle,
            displayHeader: strings.displayHeader(selectedDisplayTitle),
            displayOptions: displayOptions,
            disconnectedDisplayTitle: disconnectedDisplayTitle,
            storageTitle: strings.storageLocationMenuTitle,
            storagePathHeader: storagePathHeader,
            revealStorageOption: revealStorageOption,
            changeStorageOption: changeStorageOption,
            resetStorageOption: resetStorageOption,
            appearanceTitle: strings.appearanceMenuTitle,
            appearanceHeader: strings.appearanceHeader(strings.appearanceModeTitle(currentAppearance)),
            appearanceOptions: appearanceOptions,
            fontTitle: strings.fontMenuTitle,
            fontHeader: strings.fontHeader(strings.editorFontStyleTitle(currentFont)),
            fontSystemImage: currentFont.systemImage,
            fontOptions: fontOptions,
            languageTitle: strings.languageMenuTitle,
            languageHeader: strings.languageHeader,
            languageOptions: languageOptions,
            launchAtLoginOption: SettingsMenuOption(
                id: "system.launchAtLogin",
                title: strings.launchAtLogin,
                systemImage: "power.circle",
                isSelected: isLaunchAtLoginEnabled,
                action: .toggleLaunchAtLogin
            ),
            installCLIOption: SettingsMenuOption(
                id: "system.installCLI",
                title: strings.installCLICommand,
                systemImage: "terminal",
                action: .installCLICommand
            ),
            copyAgentSkillOption: SettingsMenuOption(
                id: "system.copyAgentSkill",
                title: strings.copyAgentSkillPrompt,
                systemImage: "sparkles",
                action: .copyAgentSkillPrompt
            ),
            quitOption: SettingsMenuOption(
                id: "system.quit",
                title: strings.quitNotchNotes,
                systemImage: "power",
                action: .quit
            )
        )
    }

    @discardableResult
    static func perform(
        _ action: SettingsMenuAction,
        settingsStore: AppSettingsStore?,
        noteStore: NoteStore?,
        workspaceState: NotebookWorkspaceState? = nil,
        currentExpandedSize: NSSize? = nil,
        pasteboard: NSPasteboard = .general
    ) -> SettingsMenuAlertContent? {
        switch action {
        case let .selectTriggerMode(mode):
            settingsStore?.triggerMode = mode
            return nil
        case let .selectDrawerSizePreset(preset):
            settingsStore?.drawerSizePreset = preset
            return nil
        case .promptCustomWindowSize:
            guard let settingsStore else { return nil }
            SettingsDialogCoordinator.promptCustomWindowSize(
                settingsStore: settingsStore,
                currentExpandedSize: currentExpandedSize,
                workspaceState: workspaceState
            )
            return nil
        case let .selectDisplay(selection):
            settingsStore?.displaySelection = selection
            return nil
        case .revealStorageLocation:
            guard let noteStore else { return nil }
            SettingsDialogCoordinator.revealStorageLocation(in: noteStore)
            return nil
        case .chooseStorageLocation:
            guard let noteStore, let settingsStore else { return nil }
            SettingsDialogCoordinator.chooseStorageLocation(
                store: noteStore,
                settingsStore: settingsStore,
                workspaceState: workspaceState
            )
            return nil
        case .resetStorageLocation:
            guard let noteStore, let settingsStore else { return nil }
            SettingsDialogCoordinator.resetStorageLocation(
                store: noteStore,
                settingsStore: settingsStore,
                workspaceState: workspaceState
            )
            return nil
        case let .selectAppearanceMode(mode):
            settingsStore?.appearanceMode = mode
            return nil
        case let .selectEditorFontStyle(style):
            settingsStore?.editorFontStyle = style
            return nil
        case let .selectLanguage(language):
            settingsStore?.language = language
            return nil
        case .toggleLaunchAtLogin:
            settingsStore?.toggleLaunchAtLogin()
            return nil
        case .installCLICommand:
            let strings = AppStrings(language: settingsStore?.language ?? .english)
            do {
                let result = try CLIInstaller.install()
                return SettingsMenuAlertContent(
                    style: .informational,
                    title: strings.cliInstalledTitle,
                    message: strings.cliInstallSuccessMessage(for: result)
                )
            } catch {
                return SettingsMenuAlertContent(
                    style: .warning,
                    title: strings.couldNotInstallCLITitle,
                    message: strings.cliInstallErrorMessage(for: error)
                )
            }
        case .copyAgentSkillPrompt:
            let language = settingsStore?.language ?? .english
            let strings = AppStrings(language: language)
            let prompt = AgentSkillSetup.installPrompt(isChinese: language == .chinese)
            pasteboard.clearContents()
            pasteboard.setString(prompt, forType: .string)
            return SettingsMenuAlertContent(
                style: .informational,
                title: strings.agentSkillPromptCopiedTitle,
                message: strings.agentSkillPromptCopiedMessage
            )
        case .quit:
            NSApp.terminate(nil)
            return nil
        }
    }
}

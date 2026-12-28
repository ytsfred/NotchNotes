import AppKit
import Combine
import NotchNotesCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var panelController: NotchPanelController?
    private let legacySleepGuardCleaner = LegacySleepGuardCleaner()
    private var statusItem: NSStatusItem?
    private var statusContextMenu: NSMenu?
    private var appMenu: NSMenu?
    private var appFocusSecondaryMenuItem: NSMenuItem?
    private var appFocusPrimaryMenuItem: NSMenuItem?
    private var statusFocusSecondaryMenuItem: NSMenuItem?
    private var statusFocusPrimaryMenuItem: NSMenuItem?
    private var pinWindowMenuItem: NSMenuItem?
    private var launchAtLoginMenuItem: NSMenuItem?
    private var triggerMenuItems: [NSMenuItem] = []
    private var appearanceMenuItems: [NSMenuItem] = []
    private var fontMenuItems: [NSMenuItem] = []
    private var languageMenuItems: [NSMenuItem] = []
    private var windowSizeMenuItems: [NSMenuItem] = []
    private var customWindowSizeMenuItem: NSMenuItem?
    private var displaySubmenu: NSMenu?
    private var storagePathMenuItem: NSMenuItem?
    private var resetStorageMenuItem: NSMenuItem?
    private var focusCancellable: AnyCancellable?
    private var languageCancellable: AnyCancellable?
    var settingsStoreOverrideForTesting: AppSettingsStore? {
        didSet {
            observeLanguageChanges()
        }
    }
    var noteStoreOverrideForTesting: NoteStore?
    var focusTimerOverrideForTesting: FocusTimer?
    var panelControllerOverrideForTesting: NotchPanelController?
    var isFocusHotkeyAvailableOverrideForTesting: Bool?

    private var currentLanguage: AppLanguage {
        activeSettingsStore?.language ?? .english
    }

    private var strings: AppStrings {
        AppStrings(language: currentLanguage)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panelController = NotchPanelController()
        panelController?.showDocked()
        buildStatusItem()
        buildMenu()
        observeLanguageChanges()
        legacySleepGuardCleaner.scheduleCleanupIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        panelController?.flush()
    }

    private func observeLanguageChanges() {
        languageCancellable = nil
        guard let settingsStore = activeSettingsStore else { return }
        languageCancellable = settingsStore.$language
            .dropFirst()
            .sink { [weak self] newLanguage in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshLocalizedUI(for: newLanguage)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshLocalizedUI(for: newLanguage)
                    }
                }
            }
    }

    func refreshLocalizedUI(for language: AppLanguage? = nil) {
        let resolvedLanguage = language ?? currentLanguage
        let resolvedStrings = AppStrings(language: resolvedLanguage)
        statusItem?.button?.toolTip = resolvedStrings.openNotchNotes
        statusContextMenu = makeStatusContextMenu(language: resolvedLanguage)
        buildMenu(for: resolvedLanguage)
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }

        button.image = NSImage(systemSymbolName: "note.text", accessibilityDescription: "NotchNotes")
        button.imagePosition = .imageOnly
        button.action = #selector(statusItemButtonClicked(_:))
        button.target = self
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.toolTip = strings.openNotchNotes

        statusContextMenu = makeStatusContextMenu()
        statusItem = item
        if let controller = panelController {
            let timer = controller.focusTimer
            focusCancellable = Publishers.CombineLatest3(timer.$seconds, timer.$active, controller.appSettingsStore.$triggerMode)
                .sink { [weak button] seconds, active, mode in
                    let visible = active && mode == .menuBar
                    button?.imagePosition = visible ? .imageLeading : .imageOnly
                    button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                    button?.title = visible ? String(format: " %02d:%02d", seconds / 60, seconds % 60) : ""
                }
        }
        panelController?.statusItemFrameProvider = { [weak button] in
            guard let button, let window = button.window else { return nil }
            return window.convertToScreen(button.convert(button.bounds, to: nil))
        }
    }

    private func buildMenu(for language: AppLanguage? = nil) {
        let resolvedStrings = AppStrings(language: language ?? currentLanguage)
        let rootItem = NSMenuItem(title: "NotchNotes", action: nil, keyEquivalent: "")
        rootItem.submenu = makeAppMenu(strings: resolvedStrings)

        let editItem = NSMenuItem(title: resolvedStrings.editMenu, action: nil, keyEquivalent: "")
        editItem.submenu = makeEditMenu(language: language ?? currentLanguage)

        let mainMenu = NSMenu()
        mainMenu.addItem(rootItem)
        mainMenu.addItem(editItem)
        let app: NSApplication? = NSApp
        app?.mainMenu = mainMenu
    }

    private func makeAppMenu(strings: AppStrings) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        let newItem = NSMenuItem(title: strings.newNoteMenu, action: #selector(newNote), keyEquivalent: "n")
        newItem.target = self
        menu.addItem(newItem)

        let prevItem = NSMenuItem(
            title: strings.previousNoteMenu,
            action: #selector(previousNote),
            keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        )
        prevItem.keyEquivalentModifierMask = [.command, .option]
        prevItem.target = self
        menu.addItem(prevItem)

        let nextItem = NSMenuItem(
            title: strings.nextNoteMenu,
            action: #selector(nextNote),
            keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!)
        )
        nextItem.keyEquivalentModifierMask = [.command, .option]
        nextItem.target = self
        menu.addItem(nextItem)

        let showItem = NSMenuItem(title: strings.showNotes, action: #selector(showNotes), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let pinTitle = (panelController?.isPinned == true || panelController?.isRightEdgeDocked == true)
            ? strings.returnToNotchMenu
            : strings.floatWindowMenu
        let pinItem = NSMenuItem(title: pinTitle, action: #selector(togglePinWindow), keyEquivalent: "p")
        pinItem.keyEquivalentModifierMask = [.command, .shift]
        pinItem.target = self
        menu.addItem(pinItem)
        pinWindowMenuItem = pinItem

        let hideItem = NSMenuItem(title: strings.hideNotes, action: #selector(hideNotes), keyEquivalent: "w")
        hideItem.target = self
        menu.addItem(hideItem)

        menu.addItem(.separator())

        let appFocusSecondary = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let appFocusPrimary = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        configureFocusMenuItems(
            primary: appFocusPrimary,
            secondary: appFocusSecondary,
            timer: activeFocusTimer,
            strings: strings
        )
        menu.addItem(appFocusSecondary)
        menu.addItem(appFocusPrimary)
        appFocusSecondaryMenuItem = appFocusSecondary
        appFocusPrimaryMenuItem = appFocusPrimary

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: strings.quitNotchNotes, action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        appMenu = menu
        return menu
    }

    func makeStatusContextMenu(language: AppLanguage? = nil) -> NSMenu {
        let resolvedLanguage = language ?? currentLanguage
        let resolvedStrings = AppStrings(language: resolvedLanguage)
        let snapshot = SettingsMenuModel.snapshot(
            settingsStore: activeSettingsStore,
            noteStore: activeNoteStore,
            language: resolvedLanguage
        )
        let menu = NSMenu()
        menu.delegate = self

        let newItem = NSMenuItem(title: resolvedStrings.newNoteMenu, action: #selector(newNote), keyEquivalent: "n")
        newItem.target = self
        menu.addItem(newItem)

        menu.addItem(.separator())

        let focusSecondary = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let focusPrimary = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        configureFocusMenuItems(
            primary: focusPrimary,
            secondary: focusSecondary,
            timer: activeFocusTimer,
            strings: resolvedStrings
        )
        menu.addItem(focusSecondary)
        menu.addItem(focusPrimary)
        statusFocusSecondaryMenuItem = focusSecondary
        statusFocusPrimaryMenuItem = focusPrimary

        menu.addItem(.separator())

        let triggerItem = NSMenuItem(title: snapshot.openTriggerTitle, action: nil, keyEquivalent: "")
        let triggerSubmenu = NSMenu(title: snapshot.openTriggerTitle)
        triggerSubmenu.delegate = self
        triggerMenuItems = snapshot.triggerOptions.map { option in
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectTriggerModeFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectTriggerMode(mode) = option.action {
                item.representedObject = mode.rawValue
            }
            item.state = option.isSelected ? .on : .off
            triggerSubmenu.addItem(item)
            return item
        }
        triggerItem.submenu = triggerSubmenu
        menu.addItem(triggerItem)

        let windowSizeItem = NSMenuItem(title: snapshot.windowSizeTitle, action: nil, keyEquivalent: "")
        let windowSizeSubmenu = NSMenu(title: snapshot.windowSizeTitle)
        windowSizeSubmenu.delegate = self
        windowSizeMenuItems = snapshot.windowSizePresetOptions.map { option in
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectDrawerSizePresetFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectDrawerSizePreset(preset) = option.action {
                item.representedObject = preset.rawValue
            }
            item.state = option.isSelected ? .on : .off
            windowSizeSubmenu.addItem(item)
            return item
        }
        windowSizeSubmenu.addItem(.separator())
        let customSizeItem = NSMenuItem(
            title: snapshot.customWindowSizeOption.title,
            action: #selector(promptCustomWindowSizeFromMenu),
            keyEquivalent: ""
        )
        customSizeItem.target = self
        customSizeItem.state = snapshot.customWindowSizeOption.isSelected ? .on : .off
        windowSizeSubmenu.addItem(customSizeItem)
        customWindowSizeMenuItem = customSizeItem
        windowSizeItem.submenu = windowSizeSubmenu
        menu.addItem(windowSizeItem)

        let displayItem = NSMenuItem(title: snapshot.displayTitle, action: nil, keyEquivalent: "")
        let builtDisplaySubmenu = NSMenu(title: snapshot.displayTitle)
        builtDisplaySubmenu.delegate = self
        displaySubmenu = builtDisplaySubmenu
        rebuildDisplaySubmenu(builtDisplaySubmenu, snapshot: snapshot)
        displayItem.submenu = builtDisplaySubmenu
        menu.addItem(displayItem)

        let storageItem = NSMenuItem(title: snapshot.storageTitle, action: nil, keyEquivalent: "")
        let storageSubmenu = NSMenu(title: snapshot.storageTitle)
        storageSubmenu.autoenablesItems = false
        storageSubmenu.delegate = self
        let pathTitle = snapshot.storagePathHeader ?? resolvedStrings.storageLocationPathHeader("")
        let pathItem = NSMenuItem(title: pathTitle, action: nil, keyEquivalent: "")
        pathItem.isEnabled = false
        storageSubmenu.addItem(pathItem)
        storagePathMenuItem = pathItem
        storageSubmenu.addItem(.separator())

        let revealStorageItem = NSMenuItem(
            title: snapshot.revealStorageOption.title,
            action: #selector(revealStorageLocationFromMenu),
            keyEquivalent: ""
        )
        revealStorageItem.target = self
        storageSubmenu.addItem(revealStorageItem)

        let changeStorageItem = NSMenuItem(
            title: snapshot.changeStorageOption.title,
            action: #selector(chooseStorageLocationFromMenu),
            keyEquivalent: ""
        )
        changeStorageItem.target = self
        storageSubmenu.addItem(changeStorageItem)

        let resetStorageItem = NSMenuItem(
            title: snapshot.resetStorageOption.title,
            action: #selector(resetStorageLocationFromMenu),
            keyEquivalent: ""
        )
        resetStorageItem.target = self
        resetStorageItem.isEnabled = snapshot.resetStorageOption.isEnabled
        storageSubmenu.addItem(resetStorageItem)
        resetStorageMenuItem = resetStorageItem
        storageItem.submenu = storageSubmenu
        menu.addItem(storageItem)

        let appearanceItem = NSMenuItem(title: snapshot.appearanceTitle, action: nil, keyEquivalent: "")
        let appearanceSubmenu = NSMenu(title: snapshot.appearanceTitle)
        appearanceSubmenu.delegate = self
        appearanceMenuItems = snapshot.appearanceOptions.map { option in
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectAppearanceModeFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectAppearanceMode(mode) = option.action {
                item.representedObject = mode.rawValue
            }
            item.state = option.isSelected ? .on : .off
            appearanceSubmenu.addItem(item)
            return item
        }
        appearanceItem.submenu = appearanceSubmenu
        menu.addItem(appearanceItem)

        let fontItem = NSMenuItem(title: snapshot.fontTitle, action: nil, keyEquivalent: "")
        let fontSubmenu = NSMenu(title: snapshot.fontTitle)
        fontSubmenu.delegate = self
        fontMenuItems = snapshot.fontOptions.map { option in
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectEditorFontStyleFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectEditorFontStyle(style) = option.action {
                item.representedObject = style.rawValue
            }
            item.state = option.isSelected ? .on : .off
            fontSubmenu.addItem(item)
            return item
        }
        fontItem.submenu = fontSubmenu
        menu.addItem(fontItem)

        let languageItem = NSMenuItem(title: snapshot.languageTitle, action: nil, keyEquivalent: "")
        let languageSubmenu = NSMenu(title: snapshot.languageTitle)
        languageSubmenu.delegate = self
        languageMenuItems = snapshot.languageOptions.map { option in
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectLanguageFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectLanguage(lang) = option.action {
                item.representedObject = lang.rawValue
            }
            item.state = option.isSelected ? .on : .off
            languageSubmenu.addItem(item)
            return item
        }
        languageItem.submenu = languageSubmenu
        menu.addItem(languageItem)

        menu.addItem(.separator())

        let launchItem = NSMenuItem(
            title: snapshot.launchAtLoginOption.title,
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchItem.target = self
        launchItem.state = snapshot.launchAtLoginOption.isSelected ? .on : .off
        menu.addItem(launchItem)
        launchAtLoginMenuItem = launchItem

        let installCLIItem = NSMenuItem(
            title: snapshot.installCLIOption.title,
            action: #selector(installCLICommandFromMenu),
            keyEquivalent: ""
        )
        installCLIItem.target = self
        menu.addItem(installCLIItem)

        let copySkillPromptItem = NSMenuItem(
            title: snapshot.copyAgentSkillOption.title,
            action: #selector(copyAgentSkillPromptFromMenu),
            keyEquivalent: ""
        )
        copySkillPromptItem.target = self
        menu.addItem(copySkillPromptItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: snapshot.quitOption.title,
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === appMenu {
            if let pinWindowMenuItem {
                let isDetached = panelController?.isPinned == true || panelController?.isRightEdgeDocked == true
                pinWindowMenuItem.title = isDetached ? strings.returnToNotchMenu : strings.floatWindowMenu
            }
            if let primary = appFocusPrimaryMenuItem, let secondary = appFocusSecondaryMenuItem {
                configureFocusMenuItems(
                    primary: primary,
                    secondary: secondary,
                    timer: activeFocusTimer,
                    strings: strings
                )
            }
            return
        }
        if let primary = statusFocusPrimaryMenuItem,
           let secondary = statusFocusSecondaryMenuItem,
           menu === statusContextMenu || menu.items.contains(where: { $0 === primary }) {
            configureFocusMenuItems(
                primary: primary,
                secondary: secondary,
                timer: activeFocusTimer,
                strings: strings
            )
        }
        if let launchAtLoginMenuItem,
           menu === statusContextMenu || menu.items.contains(where: { $0 === launchAtLoginMenuItem }) {
            activeSettingsStore?.refreshLaunchAtLoginState()
        }

        let resolvedLanguage = currentLanguage
        let snapshot = SettingsMenuModel.snapshot(
            settingsStore: activeSettingsStore,
            noteStore: activeNoteStore,
            language: resolvedLanguage
        )

        if let launchAtLoginMenuItem,
           menu === statusContextMenu || menu.items.contains(where: { $0 === launchAtLoginMenuItem }) {
            launchAtLoginMenuItem.state = snapshot.launchAtLoginOption.isSelected ? .on : .off
        }

        for (item, option) in zip(triggerMenuItems, snapshot.triggerOptions) {
            item.state = option.isSelected ? .on : .off
        }

        for (item, option) in zip(windowSizeMenuItems, snapshot.windowSizePresetOptions) {
            item.state = option.isSelected ? .on : .off
        }
        if let customWindowSizeMenuItem {
            customWindowSizeMenuItem.state = snapshot.customWindowSizeOption.isSelected ? .on : .off
            customWindowSizeMenuItem.title = snapshot.customWindowSizeOption.title
        }

        if let displaySubmenu, menu === displaySubmenu || menu === statusContextMenu {
            rebuildDisplaySubmenu(displaySubmenu, snapshot: snapshot)
        }

        if activeNoteStore != nil {
            storagePathMenuItem?.title = snapshot.storagePathHeader ?? strings.storageLocationPathHeader("")
            resetStorageMenuItem?.isEnabled = snapshot.resetStorageOption.isEnabled
        }

        for (item, option) in zip(appearanceMenuItems, snapshot.appearanceOptions) {
            item.state = option.isSelected ? .on : .off
        }

        for (item, option) in zip(fontMenuItems, snapshot.fontOptions) {
            item.state = option.isSelected ? .on : .off
        }

        for (item, option) in zip(languageMenuItems, snapshot.languageOptions) {
            item.state = option.isSelected ? .on : .off
        }
    }

    private func rebuildDisplaySubmenu(_ submenu: NSMenu, snapshot: SettingsMenuSnapshot) {
        submenu.removeAllItems()
        for option in snapshot.displayOptions {
            let item = NSMenuItem(
                title: option.title,
                action: #selector(selectDisplayFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            if case let .selectDisplay(.fixed(displayID)) = option.action {
                item.representedObject = NSNumber(value: displayID)
            } else {
                item.representedObject = nil
            }
            item.state = option.isSelected ? .on : .off
            submenu.addItem(item)
        }

        if let disconnectedTitle = snapshot.disconnectedDisplayTitle {
            submenu.addItem(.separator())
            let disconnectedItem = NSMenuItem(
                title: disconnectedTitle,
                action: nil,
                keyEquivalent: ""
            )
            disconnectedItem.isEnabled = false
            disconnectedItem.state = .on
            submenu.addItem(disconnectedItem)
        }
    }

    private var activeSettingsStore: AppSettingsStore? {
        settingsStoreOverrideForTesting ?? panelController?.appSettingsStore
    }

    private var activeNoteStore: NoteStore? {
        noteStoreOverrideForTesting ?? panelController?.noteStore
    }

    private var activePanelController: NotchPanelController? {
        panelControllerOverrideForTesting ?? panelController
    }

    private var activeFocusTimer: FocusTimer? {
        focusTimerOverrideForTesting ?? activePanelController?.focusTimer
    }

    private var isFocusHotkeyAvailable: Bool {
        if let override = isFocusHotkeyAvailableOverrideForTesting {
            return override
        }
        if let controller = activePanelController {
            return controller.isFocusHotkeyAvailable
        }
        return true
    }

    private func configureFocusMenuItems(
        primary: NSMenuItem,
        secondary: NSMenuItem,
        timer: FocusTimer?,
        strings: AppStrings
    ) {
        let hotkey = FocusHotkeySpec.defaultToggle
        let showHotkey = isFocusHotkeyAvailable
        let primaryKeyEquivalent = showHotkey ? hotkey.keyEquivalent : ""
        let primaryModifiers: NSEvent.ModifierFlags = showHotkey ? hotkey.cocoaModifiers : []
        if let timer, timer.active {
            if timer.resting && !timer.finished {
                secondary.isHidden = true
                secondary.action = nil
                secondary.target = nil

                primary.isHidden = false
                primary.title = strings.focusRestingMenu(timer.clock)
                primary.action = nil
                primary.target = nil
                primary.isEnabled = false
                primary.keyEquivalent = ""
                primary.keyEquivalentModifierMask = []
            } else if timer.resting && timer.finished {
                secondary.isHidden = false
                secondary.title = strings.focusAgainMenu
                secondary.action = #selector(repeatFocusFromMenu)
                secondary.target = self
                secondary.isEnabled = true
                secondary.keyEquivalent = ""
                secondary.keyEquivalentModifierMask = []

                primary.isHidden = false
                primary.title = strings.focusEndMenu
                primary.action = #selector(toggleFocusStartOrStopFromMenu)
                primary.target = self
                primary.isEnabled = true
                primary.keyEquivalent = primaryKeyEquivalent
                primary.keyEquivalentModifierMask = primaryModifiers
            } else {
                secondary.isHidden = false
                secondary.title = timer.paused
                    ? strings.focusResumeMenu(timer.clock)
                    : strings.focusPauseMenu(timer.clock)
                secondary.action = #selector(toggleFocusPauseFromMenu)
                secondary.target = self
                secondary.isEnabled = true
                secondary.keyEquivalent = ""
                secondary.keyEquivalentModifierMask = []

                primary.isHidden = false
                primary.title = strings.focusEndMenu
                primary.action = #selector(toggleFocusStartOrStopFromMenu)
                primary.target = self
                primary.isEnabled = true
                primary.keyEquivalent = primaryKeyEquivalent
                primary.keyEquivalentModifierMask = primaryModifiers
            }
        } else {
            secondary.isHidden = true
            secondary.action = nil
            secondary.target = nil

            primary.isHidden = false
            primary.title = strings.focusStartMenu
            primary.action = #selector(toggleFocusStartOrStopFromMenu)
            primary.target = self
            primary.isEnabled = true
            primary.keyEquivalent = primaryKeyEquivalent
            primary.keyEquivalentModifierMask = primaryModifiers
        }
    }

    func makeEditMenu(language: AppLanguage? = nil) -> NSMenu {
        let resolvedStrings = AppStrings(language: language ?? currentLanguage)
        let editMenu = NSMenu(title: resolvedStrings.editMenu)

        let undoItem = NSMenuItem(title: resolvedStrings.undo, action: Selector(("undo:")), keyEquivalent: "z")
        undoItem.target = nil
        editMenu.addItem(undoItem)

        let redoItem = NSMenuItem(title: resolvedStrings.redo, action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = nil
        editMenu.addItem(redoItem)

        editMenu.addItem(.separator())

        let cutItem = NSMenuItem(title: resolvedStrings.cut, action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        cutItem.target = nil
        editMenu.addItem(cutItem)

        let copyItem = NSMenuItem(title: resolvedStrings.copy, action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        copyItem.target = nil
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: resolvedStrings.paste, action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        pasteItem.target = nil
        editMenu.addItem(pasteItem)

        editMenu.addItem(.separator())

        let selectAllItem = NSMenuItem(title: resolvedStrings.selectAll, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = nil
        editMenu.addItem(selectAllItem)

        editMenu.addItem(.separator())

        for command in MarkdownCommand.allCases {
            editMenu.addItem(markdownCommandItem(command: command, strings: resolvedStrings))
        }

        let headingMenuItem = NSMenuItem(title: resolvedStrings.headingMenu, action: nil, keyEquivalent: "")
        let headingMenu = NSMenu(title: resolvedStrings.headingMenu)
        for level in 1...3 {
            let item = NSMenuItem(
                title: resolvedStrings.headingLevel(level),
                action: #selector(performMarkdownHeadingShortcut(_:)),
                keyEquivalent: "\(level)"
            )
            item.keyEquivalentModifierMask = [.command, .option]
            item.tag = level
            item.target = self
            headingMenu.addItem(item)
        }
        headingMenuItem.submenu = headingMenu
        editMenu.addItem(headingMenuItem)

        editMenu.addItem(.separator())

        let findMenuItem = NSMenuItem(title: resolvedStrings.findMenu, action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: resolvedStrings.findMenu)
        findMenu.addItem(findCommand(
            title: resolvedStrings.findEllipsis,
            action: .showFindInterface,
            keyEquivalent: "f"
        ))
        findMenu.addItem(findCommand(
            title: resolvedStrings.findNext,
            action: .nextMatch,
            keyEquivalent: "g"
        ))
        let previousItem = findCommand(
            title: resolvedStrings.findPrevious,
            action: .previousMatch,
            keyEquivalent: "g"
        )
        previousItem.keyEquivalentModifierMask = [.command, .shift]
        findMenu.addItem(previousItem)
        findMenuItem.submenu = findMenu
        editMenu.addItem(findMenuItem)

        return editMenu
    }

    private func markdownCommandItem(
        command: MarkdownCommand,
        strings: AppStrings
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: strings.markdownCommandTitle(command),
            action: #selector(performMarkdownCommandShortcut(_:)),
            keyEquivalent: command.shortcutKeyEquivalent
        )
        item.keyEquivalentModifierMask = command.shortcutModifiers
        item.representedObject = command.id
        item.target = self
        return item
    }

    @objc private func performMarkdownCommandShortcut(_ sender: NSMenuItem) {
        guard let commandID = sender.representedObject as? String else { return }
        NotificationCenter.default.post(
            name: .notchNotesMarkdownShortcut,
            object: activeShortcutTarget,
            userInfo: [MarkdownShortcutUserInfoKey.commandID: commandID]
        )
    }

    @objc private func performMarkdownHeadingShortcut(_ sender: NSMenuItem) {
        NotificationCenter.default.post(
            name: .notchNotesMarkdownShortcut,
            object: activeShortcutTarget,
            userInfo: [MarkdownShortcutUserInfoKey.headingLevel: sender.tag]
        )
    }

    private var activeShortcutTarget: Any? {
        if let responder = NSApp.keyWindow?.firstResponder as? NSTextView {
            return responder
        }
        return NSApp.keyWindow
    }

    private func findCommand(
        title: String,
        action: NSTextFinder.Action,
        keyEquivalent: String
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(NSTextView.performFindPanelAction(_:)),
            keyEquivalent: keyEquivalent
        )
        item.tag = action.rawValue
        item.target = nil
        return item
    }

    @objc private func statusItemButtonClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isContextClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true

        if isContextClick {
            statusContextMenu?.popUp(
                positioning: nil,
                at: NSPoint(x: sender.bounds.midX, y: sender.bounds.minY),
                in: sender
            )
        } else {
            panelController?.toggle(animated: true)
        }
    }

    @objc private func newNote() {
        panelController?.createNote()
    }

    @objc private func previousNote() {
        panelController?.selectPreviousNotePage()
    }

    @objc private func nextNote() {
        panelController?.selectNextNotePage()
    }

    @objc private func showNotes() {
        panelController?.expand(animated: true)
    }

    @objc private func togglePinWindow() {
        panelController?.togglePinned(animated: true)
    }

    @objc private func hideNotes() {
        panelController?.collapse(animated: true, returnFocus: true)
    }

    @objc func toggleFocusStartOrStopFromMenu() {
        if let controller = activePanelController {
            controller.toggleFocusStartOrStop()
        } else {
            focusTimerOverrideForTesting?.toggleStartOrStop()
        }
    }

    @objc func toggleFocusPauseFromMenu() {
        if let controller = activePanelController {
            controller.toggleFocusPause()
        } else {
            focusTimerOverrideForTesting?.togglePause()
        }
    }

    @objc func repeatFocusFromMenu() {
        if let controller = activePanelController {
            controller.repeatFocus()
        } else {
            focusTimerOverrideForTesting?.repeatFocus()
        }
    }

    @objc func selectTriggerModeFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let mode = TriggerMode(rawValue: rawValue) else {
            return
        }
        performSharedSettingsAction(.selectTriggerMode(mode))
    }

    @objc func selectAppearanceModeFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let mode = AppearanceMode(rawValue: rawValue) else {
            return
        }
        performSharedSettingsAction(.selectAppearanceMode(mode))
    }

    @objc func selectEditorFontStyleFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let style = EditorFontStyle(rawValue: rawValue) else {
            return
        }
        performSharedSettingsAction(.selectEditorFontStyle(style))
    }

    @objc func selectLanguageFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let language = AppLanguage(rawValue: rawValue) else {
            return
        }
        performSharedSettingsAction(.selectLanguage(language))
        refreshLocalizedUI()
    }

    @objc func selectDrawerSizePresetFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let preset = DrawerSizePreset(rawValue: rawValue) else {
            return
        }
        performSharedSettingsAction(.selectDrawerSizePreset(preset))
    }

    @objc func promptCustomWindowSizeFromMenu() {
        performSharedSettingsAction(.promptCustomWindowSize)
    }

    @objc func selectDisplayFromMenu(_ sender: NSMenuItem) {
        let selection: DisplaySelection
        if let number = sender.representedObject as? NSNumber {
            selection = .fixed(CGDirectDisplayID(number.uint32Value))
        } else {
            selection = .followPointer
        }
        performSharedSettingsAction(.selectDisplay(selection))
    }

    @objc func revealStorageLocationFromMenu() {
        performSharedSettingsAction(.revealStorageLocation)
    }

    @objc func chooseStorageLocationFromMenu() {
        performSharedSettingsAction(.chooseStorageLocation)
    }

    @objc func resetStorageLocationFromMenu() {
        performSharedSettingsAction(.resetStorageLocation)
    }

    @objc func toggleLaunchAtLogin() {
        guard let settingsStore = activeSettingsStore else { return }
        performSharedSettingsAction(.toggleLaunchAtLogin)
        launchAtLoginMenuItem?.state = settingsStore.isLaunchAtLoginEnabled ? .on : .off

        if panelController?.isExpanded != true,
           settingsStoreOverrideForTesting == nil,
           let errorMessage = settingsStore.launchAtLoginErrorMessage {
            let needsApproval = settingsStore.launchAtLoginNeedsApproval
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = strings.couldNotUpdateLaunchAtLoginTitle
            alert.informativeText = errorMessage
            if needsApproval {
                alert.addButton(withTitle: strings.openSystemSettings)
            }
            alert.addButton(withTitle: strings.ok)
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            if needsApproval, response == .alertFirstButtonReturn {
                settingsStore.openLaunchAtLoginApprovalSettings()
            } else {
                settingsStore.dismissLaunchAtLoginError()
            }
        }
    }

    @discardableResult
    func copyAgentSkillPrompt(to pasteboard: NSPasteboard = .general) -> String {
        _ = SettingsMenuModel.perform(
            .copyAgentSkillPrompt,
            settingsStore: activeSettingsStore,
            noteStore: activeNoteStore,
            pasteboard: pasteboard
        )
        return pasteboard.string(forType: .string) ?? ""
    }

    @objc func copyAgentSkillPromptFromMenu() {
        let alertContent = performSharedSettingsAction(.copyAgentSkillPrompt)
        presentMenuAlertIfNeeded(alertContent)
    }

    @objc func installCLICommandFromMenu() {
        let alertContent = performSharedSettingsAction(.installCLICommand)
        presentMenuAlertIfNeeded(alertContent)
    }

    @discardableResult
    private func performSharedSettingsAction(_ action: SettingsMenuAction) -> SettingsMenuAlertContent? {
        SettingsMenuModel.perform(
            action,
            settingsStore: activeSettingsStore,
            noteStore: activeNoteStore,
            workspaceState: panelController?.workspaceState,
            currentExpandedSize: panelController?.currentExpandedSize
        )
    }

    private func presentMenuAlertIfNeeded(_ content: SettingsMenuAlertContent?) {
        guard settingsStoreOverrideForTesting == nil, let content else { return }
        let alert = NSAlert()
        alert.alertStyle = content.style
        alert.messageText = content.title
        alert.informativeText = content.message
        alert.addButton(withTitle: strings.ok)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

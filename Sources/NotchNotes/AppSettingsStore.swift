import AppKit
import Combine
import CoreGraphics
import Foundation

enum TriggerMode: String, CaseIterable, Identifiable {
    case hover
    case click
    case menuBar

    var id: String { rawValue }

    var title: String {
        title(for: .english)
    }

    func title(for language: AppLanguage) -> String {
        AppStrings(language: language).triggerModeTitle(self)
    }

    var systemImage: String {
        switch self {
        case .hover:
            return "cursorarrow.motionlines"
        case .click:
            return "cursorarrow.click.2"
        case .menuBar:
            return "menubar.rectangle"
        }
    }
}

enum DrawerSizePreset: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large
    case custom

    var id: String { rawValue }

    var title: String {
        title(for: .english)
    }

    func title(for language: AppLanguage) -> String {
        AppStrings(language: language).drawerSizePresetTitle(self)
    }

    var referenceSize: NSSize? {
        switch self {
        case .small:
            return NSSize(width: 420, height: 340)
        case .medium:
            return NSSize(width: 480, height: 408)
        case .large:
            return NSSize(width: 620, height: 540)
        case .custom:
            return nil
        }
    }

    var systemImage: String {
        switch self {
        case .small:
            return "rectangle.compress.vertical"
        case .medium:
            return "rectangle"
        case .large:
            return "rectangle.expand.vertical"
        case .custom:
            return "slider.horizontal.3"
        }
    }
}

enum DrawerSizeBounds {
    static let minWidth: CGFloat = 400
    static let maxWidth: CGFloat = 1200
    static let minHeight: CGFloat = 300
    static let maxHeight: CGFloat = 900
    static let defaultCustomWidth: CGFloat = 480
    static let defaultCustomHeight: CGFloat = 408

    static func clampWidth(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultCustomWidth }
        return min(max(value.rounded(), minWidth), maxWidth)
    }

    static func clampHeight(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return defaultCustomHeight }
        return min(max(value.rounded(), minHeight), maxHeight)
    }
}

struct DrawerSizePreference: Equatable, Sendable {
    let preset: DrawerSizePreset
    let customSize: NSSize

    static let defaultPreference = DrawerSizePreference(
        preset: .medium,
        customSize: NSSize(
            width: DrawerSizeBounds.defaultCustomWidth,
            height: DrawerSizeBounds.defaultCustomHeight
        )
    )

    static func parseCustomSize(widthText: String, heightText: String) -> NSSize? {
        guard let rawWidth = parseDimension(widthText),
              let rawHeight = parseDimension(heightText),
              rawWidth > 0,
              rawHeight > 0 else {
            return nil
        }
        return NSSize(
            width: DrawerSizeBounds.clampWidth(rawWidth),
            height: DrawerSizeBounds.clampHeight(rawHeight)
        )
    }

    private static func parseDimension(_ rawText: String) -> CGFloat? {
        var trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["pt", "px"] where trimmed.hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else {
            return nil
        }
        return CGFloat(value)
    }
}

enum DisplaySelection: Equatable, Sendable {
    case followPointer
    case fixed(CGDirectDisplayID)
}

@MainActor
final class AppSettingsStore: ObservableObject {
    @Published var triggerMode: TriggerMode {
        didSet {
            defaults.set(triggerMode.rawValue, forKey: Self.triggerModeKey)
        }
    }
    @Published var selectedDisplayID: CGDirectDisplayID? {
        didSet {
            if let selectedDisplayID {
                defaults.set(Int(selectedDisplayID), forKey: Self.selectedDisplayIDKey)
            } else {
                defaults.removeObject(forKey: Self.selectedDisplayIDKey)
            }
        }
    }
    @Published var drawerSizePreset: DrawerSizePreset {
        didSet {
            defaults.set(drawerSizePreset.rawValue, forKey: Self.drawerSizePresetKey)
            publishDrawerSizePreferenceIfNeeded()
        }
    }
    @Published var customDrawerWidth: CGFloat {
        didSet {
            let clamped = DrawerSizeBounds.clampWidth(customDrawerWidth)
            if customDrawerWidth != clamped {
                customDrawerWidth = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Self.customDrawerWidthKey)
            publishDrawerSizePreferenceIfNeeded()
        }
    }
    @Published var customDrawerHeight: CGFloat {
        didSet {
            let clamped = DrawerSizeBounds.clampHeight(customDrawerHeight)
            if customDrawerHeight != clamped {
                customDrawerHeight = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Self.customDrawerHeightKey)
            publishDrawerSizePreferenceIfNeeded()
        }
    }
    @Published private(set) var drawerSizePreference: DrawerSizePreference
    @Published var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Self.languageKey)
        }
    }
    @Published var appearanceMode: AppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
            refreshTheme()
        }
    }
    @Published var printPaperStyle: PaperStyle {
        didSet {
            defaults.set(printPaperStyle.rawValue, forKey: Self.printPaperStyleKey)
        }
    }
    @Published var editorFontStyle: EditorFontStyle {
        didSet {
            defaults.set(editorFontStyle.rawValue, forKey: Self.editorFontStyleKey)
        }
    }
    @Published var focusMinutes: Int {
        didSet {
            let resolved = FocusTimer.resolvedFocusMinutes(focusMinutes)
            if focusMinutes != resolved {
                focusMinutes = resolved
                return
            }
            defaults.set(resolved, forKey: Self.focusMinutesKey)
        }
    }
    var resolvedEditorFont: ResolvedEditorFont {
        EditorFontResolver.resolve(style: editorFontStyle)
    }
    /// The theme drawn right now: the chosen appearance, or the system's when following it.
    @Published private(set) var theme: NotchTheme
    private var systemAppearanceIsDark: Bool
    private var systemAppearanceObservation: NSKeyValueObservation?
    @Published private(set) var isLaunchAtLoginEnabled = false
    @Published private(set) var launchAtLoginErrorMessage: String?
    @Published private(set) var launchAtLoginNeedsApproval = false

    private static let triggerModeKey = "notchNotes.triggerMode"
    private static let selectedDisplayIDKey = "notchNotes.selectedDisplayID"
    private static let drawerSizePresetKey = "notchNotes.drawerSizePreset"
    private static let customDrawerWidthKey = "notchNotes.customDrawerWidth"
    private static let customDrawerHeightKey = "notchNotes.customDrawerHeight"
    private static let languageKey = "notchNotes.language"
    private static let appearanceModeKey = "notchNotes.appearanceMode"
    private static let printPaperStyleKey = "notchNotes.printPaperStyle"
    private static let editorFontStyleKey = "notchNotes.editorFontStyle"
    static let focusMinutesKey = "notchNotes.focusMinutes"

    private let defaults: UserDefaults
    private let launchAtLoginController: any LaunchAtLoginControlling
    private var applicationDidBecomeActiveCancellable: AnyCancellable?
    private var isBatchUpdatingDrawerSize = false

    var strings: AppStrings {
        AppStrings(language: language)
    }

    func systemAppearanceDidChange(isDark: Bool) {
        guard systemAppearanceIsDark != isDark else { return }
        systemAppearanceIsDark = isDark
        refreshTheme()
    }

    /// Follows the system light/dark switch. Panels force their own appearance,
    /// so the application's effective appearance is the system one.
    func startObservingSystemAppearance() {
        guard systemAppearanceObservation == nil, let app = NSApp else { return }
        systemAppearanceDidChange(isDark: Self.isDark(app.effectiveAppearance))
        systemAppearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, change in
            guard let appearance = change.newValue else { return }
            let isDark = Self.isDark(appearance)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.systemAppearanceDidChange(isDark: isDark) }
            } else {
                Task { @MainActor [weak self] in
                    self?.systemAppearanceDidChange(isDark: isDark)
                }
            }
        }
    }

    private func refreshTheme() {
        let next = NotchTheme.resolve(mode: appearanceMode, systemIsDark: systemAppearanceIsDark)
        if theme != next { theme = next }
    }

    private static func currentSystemAppearanceIsDark() -> Bool {
        guard let app = NSApp else { return true }
        return isDark(app.effectiveAppearance)
    }

    private static func loadFocusMinutes(from defaults: UserDefaults) -> Int {
        guard let raw = defaults.object(forKey: focusMinutesKey) as? NSNumber else {
            return FocusTimer.defaultFocusMinutes
        }
        if CFGetTypeID(raw) == CFBooleanGetTypeID() {
            return FocusTimer.defaultFocusMinutes
        }
        let intVal = raw.intValue
        guard raw.doubleValue == Double(intVal) else {
            return FocusTimer.defaultFocusMinutes
        }
        return FocusTimer.resolvedFocusMinutes(intVal)
    }

    nonisolated private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    var displaySelection: DisplaySelection {
        get {
            selectedDisplayID.map(DisplaySelection.fixed) ?? .followPointer
        }
        set {
            switch newValue {
            case .followPointer:
                selectedDisplayID = nil
            case let .fixed(displayID):
                selectedDisplayID = displayID
            }
        }
    }

    func setCustomDrawerSize(width: CGFloat, height: CGFloat) {
        let clampedWidth = DrawerSizeBounds.clampWidth(width)
        let clampedHeight = DrawerSizeBounds.clampHeight(height)
        isBatchUpdatingDrawerSize = true
        customDrawerWidth = clampedWidth
        customDrawerHeight = clampedHeight
        drawerSizePreset = .custom
        isBatchUpdatingDrawerSize = false
        publishDrawerSizePreferenceIfNeeded()
    }

    private func publishDrawerSizePreferenceIfNeeded() {
        guard !isBatchUpdatingDrawerSize else { return }
        let next = DrawerSizePreference(
            preset: drawerSizePreset,
            customSize: NSSize(width: customDrawerWidth, height: customDrawerHeight)
        )
        if drawerSizePreference != next {
            drawerSizePreference = next
        }
    }

    var canConfigureLaunchAtLogin: Bool {
        launchAtLoginController.canConfigure
    }

    init(
        defaults: UserDefaults = .standard,
        launchAtLoginController: (any LaunchAtLoginControlling)? = nil,
        preferredLanguages: [String] = Bundle.main.bundleURL.pathExtension == "app"
            ? Locale.preferredLanguages
            : ["en"],
        systemAppearanceIsDark: Bool? = nil
    ) {
        self.defaults = defaults
        self.launchAtLoginController = launchAtLoginController ?? LaunchAtLoginController()

        let rawMode = defaults.string(forKey: Self.triggerModeKey)
        triggerMode = rawMode.flatMap(TriggerMode.init(rawValue:)) ?? .hover
        selectedDisplayID = (defaults.object(forKey: Self.selectedDisplayIDKey) as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
        let initialPreset = defaults.string(forKey: Self.drawerSizePresetKey)
            .flatMap(DrawerSizePreset.init(rawValue:)) ?? .medium
        let storedCustomWidth = (defaults.object(forKey: Self.customDrawerWidthKey) as? NSNumber)
            .map { CGFloat($0.doubleValue) } ?? DrawerSizeBounds.defaultCustomWidth
        let storedCustomHeight = (defaults.object(forKey: Self.customDrawerHeightKey) as? NSNumber)
            .map { CGFloat($0.doubleValue) } ?? DrawerSizeBounds.defaultCustomHeight
        let clampedWidth = DrawerSizeBounds.clampWidth(storedCustomWidth)
        let clampedHeight = DrawerSizeBounds.clampHeight(storedCustomHeight)
        drawerSizePreset = initialPreset
        customDrawerWidth = clampedWidth
        customDrawerHeight = clampedHeight
        drawerSizePreference = DrawerSizePreference(
            preset: initialPreset,
            customSize: NSSize(width: clampedWidth, height: clampedHeight)
        )
        language = defaults.string(forKey: Self.languageKey)
            .flatMap(AppLanguage.init(rawValue:))
            ?? AppLanguage.defaultLanguage(forPreferredLanguages: preferredLanguages)
        let initialAppearance = defaults.string(forKey: Self.appearanceModeKey)
            .flatMap(AppearanceMode.init(rawValue:)) ?? .system
        printPaperStyle = defaults.string(forKey: Self.printPaperStyleKey)
            .flatMap(PaperStyle.init(rawValue:)) ?? .receipt
        editorFontStyle = defaults.string(forKey: Self.editorFontStyleKey)
            .flatMap(EditorFontStyle.init(rawValue:)) ?? .handwritten
        focusMinutes = Self.loadFocusMinutes(from: defaults)
        let systemIsDark = systemAppearanceIsDark ?? Self.currentSystemAppearanceIsDark()
        appearanceMode = initialAppearance
        self.systemAppearanceIsDark = systemIsDark
        theme = NotchTheme.resolve(mode: initialAppearance, systemIsDark: systemIsDark)

        refreshLaunchAtLoginState()
        applicationDidBecomeActiveCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.refreshLaunchAtLoginState()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.refreshLaunchAtLoginState()
                    }
                }
            }
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        dismissLaunchAtLoginError()

        guard canConfigureLaunchAtLogin else {
            isLaunchAtLoginEnabled = false
            if enabled {
                launchAtLoginErrorMessage = LaunchAtLoginError.notPackaged.userMessage(for: language)
            }
            return
        }

        do {
            if enabled {
                try launchAtLoginController.register()
            } else {
                try launchAtLoginController.unregister()
            }
        } catch {
            refreshLaunchAtLoginState()
            if let launchError = error as? LaunchAtLoginError {
                launchAtLoginNeedsApproval = launchError == .approvalRequired
                launchAtLoginErrorMessage = launchError.userMessage(for: language)
            } else {
                launchAtLoginNeedsApproval = launchAtLoginController.status == .requiresApproval
                launchAtLoginErrorMessage = error.localizedDescription
            }
            return
        }

        refreshLaunchAtLoginState()
        if enabled, launchAtLoginController.status == .requiresApproval {
            launchAtLoginNeedsApproval = true
            launchAtLoginErrorMessage = LaunchAtLoginError.approvalRequired.userMessage(for: language)
        }
    }

    func toggleLaunchAtLogin() {
        setLaunchAtLoginEnabled(!isLaunchAtLoginEnabled)
    }

    func refreshLaunchAtLoginState() {
        let status = launchAtLoginController.status
        let isEnabled = canConfigureLaunchAtLogin && status.isEnabled
        if isLaunchAtLoginEnabled != isEnabled {
            isLaunchAtLoginEnabled = isEnabled
        }
        if isEnabled, launchAtLoginNeedsApproval {
            dismissLaunchAtLoginError()
        }
    }

    func dismissLaunchAtLoginError() {
        launchAtLoginErrorMessage = nil
        launchAtLoginNeedsApproval = false
    }

    func openLaunchAtLoginApprovalSettings() {
        dismissLaunchAtLoginError()
        launchAtLoginController.openApprovalSettings()
    }
}

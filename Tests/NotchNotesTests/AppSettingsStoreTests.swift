import AppKit
import Combine
import Foundation
import XCTest
@testable import NotchNotes

@MainActor
final class AppSettingsStoreTests: XCTestCase {
    func testMenuBarOnlyModeSurvivesRestartAndCanBeChangedBack() {
        let defaults = makeDefaults()
        let store = AppSettingsStore(defaults: defaults)

        store.triggerMode = .menuBar
        let restored = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(restored.triggerMode, .menuBar)

        restored.triggerMode = .hover
        let switchedBack = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(switchedBack.triggerMode, .hover)
    }

    func testSelectedDisplayIDPersistsAndRestores() {
        let defaults = makeDefaults()
        defaults.set(1234, forKey: "notchNotes.selectedDisplayID")

        let store = AppSettingsStore(defaults: defaults)

        XCTAssertEqual(store.selectedDisplayID, 1234)

        store.selectedDisplayID = 5678
        XCTAssertEqual(defaults.integer(forKey: "notchNotes.selectedDisplayID"), 5678)

        store.selectedDisplayID = nil
        XCTAssertNil(defaults.object(forKey: "notchNotes.selectedDisplayID"))
    }

    func testDisplaySelectionBridgesFollowPointerAndFixedDisplayID() {
        let defaults = makeDefaults()
        let store = AppSettingsStore(defaults: defaults)

        XCTAssertEqual(store.displaySelection, .followPointer)
        XCTAssertNil(store.selectedDisplayID)

        store.displaySelection = .fixed(4242)
        XCTAssertEqual(store.selectedDisplayID, 4242)
        XCTAssertEqual(store.displaySelection, .fixed(4242))

        let restored = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(restored.displaySelection, .fixed(4242))

        restored.displaySelection = .followPointer
        XCTAssertNil(restored.selectedDisplayID)
        XCTAssertEqual(restored.displaySelection, .followPointer)
    }

    func testDrawerSizePresetAndCustomDimensionsPersistAndClamp() {
        let defaults = makeDefaults()
        let store = AppSettingsStore(defaults: defaults)

        XCTAssertEqual(store.drawerSizePreset, .medium)
        XCTAssertEqual(store.customDrawerWidth, DrawerSizeBounds.defaultCustomWidth)
        XCTAssertEqual(store.customDrawerHeight, DrawerSizeBounds.defaultCustomHeight)

        store.drawerSizePreset = .large
        let restoredLarge = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(restoredLarge.drawerSizePreset, .large)

        restoredLarge.setCustomDrawerSize(width: 680, height: 520)
        XCTAssertEqual(restoredLarge.drawerSizePreset, .custom)
        XCTAssertEqual(restoredLarge.customDrawerWidth, 680)
        XCTAssertEqual(restoredLarge.customDrawerHeight, 520)

        let restoredCustom = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(restoredCustom.drawerSizePreset, .custom)
        XCTAssertEqual(restoredCustom.customDrawerWidth, 680)
        XCTAssertEqual(restoredCustom.customDrawerHeight, 520)

        // Out-of-bounds values clamp cleanly to safe limits.
        restoredCustom.setCustomDrawerSize(width: 120, height: 9999)
        XCTAssertEqual(restoredCustom.customDrawerWidth, DrawerSizeBounds.minWidth)
        XCTAssertEqual(restoredCustom.customDrawerHeight, DrawerSizeBounds.maxHeight)

        // Corrupted persisted values fall back and clamp safely on init.
        defaults.set("invalid-preset", forKey: "notchNotes.drawerSizePreset")
        defaults.set(99999.0, forKey: "notchNotes.customDrawerWidth")
        defaults.set(-50.0, forKey: "notchNotes.customDrawerHeight")
        let recovered = AppSettingsStore(defaults: defaults)
        XCTAssertEqual(recovered.drawerSizePreset, .medium)
        XCTAssertEqual(recovered.customDrawerWidth, DrawerSizeBounds.maxWidth)
        XCTAssertEqual(recovered.customDrawerHeight, DrawerSizeBounds.minHeight)
    }

    func testCustomWindowSizeParserValidatesAndClampsInput() {
        XCTAssertEqual(
            DrawerSizePreference.parseCustomSize(widthText: " 640 ", heightText: "480"),
            NSSize(width: 640, height: 480)
        )
        XCTAssertEqual(
            DrawerSizePreference.parseCustomSize(widthText: "700pt", heightText: "500 px"),
            NSSize(width: 700, height: 500)
        )
        XCTAssertEqual(
            DrawerSizePreference.parseCustomSize(widthText: "200", heightText: "2000"),
            NSSize(width: DrawerSizeBounds.minWidth, height: DrawerSizeBounds.maxHeight)
        )
        XCTAssertNil(DrawerSizePreference.parseCustomSize(widthText: "", heightText: "480"))
        XCTAssertNil(DrawerSizePreference.parseCustomSize(widthText: "abc", heightText: "480"))
        XCTAssertNil(DrawerSizePreference.parseCustomSize(widthText: "0", heightText: "480"))
        XCTAssertNil(DrawerSizePreference.parseCustomSize(widthText: "-400", heightText: "480"))
    }

    func testSetCustomDrawerSizePublishesPreferenceAtomicallyOnce() {
        let defaults = makeDefaults()
        let store = AppSettingsStore(defaults: defaults)
        var received: [DrawerSizePreference] = []
        let cancellable = store.$drawerSizePreference
            .dropFirst()
            .sink { received.append($0) }
        defer { cancellable.cancel() }

        store.setCustomDrawerSize(width: 640, height: 500)

        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(
            received.first,
            DrawerSizePreference(preset: .custom, customSize: NSSize(width: 640, height: 500))
        )
    }

    func testStatusContextMenuOmitsPermissionSetupAndKeepsLaunchAtLogin() {
        let controller = FakeLaunchAtLoginController(status: .notRegistered)
        let store = AppSettingsStore(defaults: makeDefaults(), launchAtLoginController: controller)
        let appDelegate = AppDelegate()
        appDelegate.settingsStoreOverrideForTesting = store

        let removedTitles = ["权限设置", "Permission Setup", "권한 설정"]
        for language in AppLanguage.allCases {
            let menu = appDelegate.makeStatusContextMenu(language: language)
            let titles = menu.items.map(\.title)
            for removed in removedTitles {
                XCTAssertFalse(titles.contains(removed), "Status menu in \(language) must not contain '\(removed)'")
            }
            XCTAssertTrue(
                titles.contains(AppStrings(language: language).launchAtLogin),
                "Status menu in \(language) must still contain Launch at Login"
            )
        }
    }

    func testLaunchAtLoginTogglesOnAndOffWithoutRegisteringOnInit() {
        let controller = FakeLaunchAtLoginController(status: .notRegistered)
        let store = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )

        XCTAssertTrue(store.canConfigureLaunchAtLogin)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertNil(store.launchAtLoginErrorMessage)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertEqual(controller.registerCallCount, 0)
        XCTAssertEqual(controller.unregisterCallCount, 0)

        store.toggleLaunchAtLogin()
        XCTAssertEqual(controller.registerCallCount, 1)
        XCTAssertTrue(store.isLaunchAtLoginEnabled)
        XCTAssertNil(store.launchAtLoginErrorMessage)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)

        store.toggleLaunchAtLogin()
        XCTAssertEqual(controller.unregisterCallCount, 1)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertNil(store.launchAtLoginErrorMessage)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)

        controller.status = .enabled
        let restored = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )
        XCTAssertTrue(restored.isLaunchAtLoginEnabled)
        XCTAssertEqual(controller.registerCallCount, 1)
    }

    func testUnpackagedEnvironmentBlocksLaunchAtLoginWithoutCallingRegister() {
        let controller = FakeLaunchAtLoginController(canConfigure: false, status: .notRegistered)
        let store = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )

        XCTAssertFalse(store.canConfigureLaunchAtLogin)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)

        store.setLaunchAtLoginEnabled(true)
        XCTAssertEqual(controller.registerCallCount, 0)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertEqual(
            store.launchAtLoginErrorMessage,
            LaunchAtLoginError.notPackaged.userMessage
        )

        store.dismissLaunchAtLoginError()
        XCTAssertNil(store.launchAtLoginErrorMessage)

        store.setLaunchAtLoginEnabled(false)
        XCTAssertEqual(controller.unregisterCallCount, 0)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertNil(store.launchAtLoginErrorMessage)
    }

    func testLaunchAtLoginRequiresApprovalSurfacesSettingsAction() {
        let controller = FakeLaunchAtLoginController(status: .notRegistered)
        controller.registerError = .approvalRequired
        let store = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )

        store.setLaunchAtLoginEnabled(true)
        XCTAssertEqual(controller.registerCallCount, 1)
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertTrue(store.launchAtLoginNeedsApproval)
        XCTAssertEqual(
            store.launchAtLoginErrorMessage,
            LaunchAtLoginError.approvalRequired.userMessage
        )

        store.openLaunchAtLoginApprovalSettings()
        XCTAssertEqual(controller.openApprovalSettingsCallCount, 1)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertNil(store.launchAtLoginErrorMessage)
    }

    func testRefreshLaunchAtLoginStateSyncsExternalChangesAndApplicationActivation() {
        let controller = FakeLaunchAtLoginController(status: .notRegistered)
        controller.registerError = .approvalRequired
        let store = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )

        store.setLaunchAtLoginEnabled(true)
        XCTAssertTrue(store.launchAtLoginNeedsApproval)
        XCTAssertNotNil(store.launchAtLoginErrorMessage)

        controller.status = .enabled
        store.refreshLaunchAtLoginState()
        XCTAssertTrue(store.isLaunchAtLoginEnabled)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertNil(store.launchAtLoginErrorMessage)

        controller.status = .requiresApproval
        NotificationCenter.default.post(
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        XCTAssertFalse(store.isLaunchAtLoginEnabled)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertNil(store.launchAtLoginErrorMessage)

        controller.status = .enabled
        NotificationCenter.default.post(
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        XCTAssertTrue(store.isLaunchAtLoginEnabled)
    }

    func testLaunchAtLoginUnregisterFailurePreservesEnabledStateAndReportsError() {
        let controller = FakeLaunchAtLoginController(status: .enabled)
        controller.unregisterError = .unregistrationFailed("Permission denied.")
        let store = AppSettingsStore(
            defaults: makeDefaults(),
            launchAtLoginController: controller
        )

        XCTAssertTrue(store.isLaunchAtLoginEnabled)

        store.setLaunchAtLoginEnabled(false)
        XCTAssertEqual(controller.unregisterCallCount, 1)
        XCTAssertTrue(store.isLaunchAtLoginEnabled)
        XCTAssertFalse(store.launchAtLoginNeedsApproval)
        XCTAssertEqual(
            store.launchAtLoginErrorMessage,
            LaunchAtLoginError.unregistrationFailed("Permission denied.").userMessage
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppSettingsStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults.removeTestSuiteAndPlist(named: suiteName)
        }
        return defaults
    }
}

@MainActor
private final class FakeLaunchAtLoginController: LaunchAtLoginControlling {
    var canConfigure: Bool
    var status: LaunchAtLoginStatus
    var registerError: LaunchAtLoginError?
    var unregisterError: LaunchAtLoginError?
    var statusAfterRegister: LaunchAtLoginStatus = .enabled
    var statusAfterUnregister: LaunchAtLoginStatus = .notRegistered
    private(set) var registerCallCount = 0
    private(set) var unregisterCallCount = 0
    private(set) var openApprovalSettingsCallCount = 0

    init(
        canConfigure: Bool = true,
        status: LaunchAtLoginStatus = .notRegistered
    ) {
        self.canConfigure = canConfigure
        self.status = status
    }

    func register() throws {
        registerCallCount += 1
        if let registerError {
            if registerError == .approvalRequired {
                status = .requiresApproval
            }
            throw registerError
        }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregisterCallCount += 1
        if let unregisterError {
            throw unregisterError
        }
        status = statusAfterUnregister
    }

    func openApprovalSettings() {
        openApprovalSettingsCallCount += 1
    }
}

extension UserDefaults {
    static func removeTestSuiteAndPlist(named suiteName: String) {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        CFPreferencesAppSynchronize(suiteName as CFString)
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
    }

    func removeTestSuiteAndPlist(named suiteName: String) {
        Self.removeTestSuiteAndPlist(named: suiteName)
    }
}

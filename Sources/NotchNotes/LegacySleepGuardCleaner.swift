import Foundation
import OSLog
import ServiceManagement

/// Minimal protocol exposing only status inspection and unregistration for the
/// retired SleepGuard LaunchDaemon. Intentionally omits `register()` so this
/// migration helper can never re-register the removed daemon.
protocol LegacySleepDaemonUnregistering: Sendable {
    var status: SMAppService.Status { get }
    func unregister() async throws
}

private struct LiveLegacySleepDaemonService: LegacySleepDaemonUnregistering {
    let plistName: String

    var status: SMAppService.Status {
        SMAppService.daemon(plistName: plistName).status
    }

    func unregister() async throws {
        try await SMAppService.daemon(plistName: plistName).unregister()
    }
}

/// One-time background cleanup for the removed keep-awake LaunchDaemon
/// (`io.github.oiloil.NotchNotes.SleepGuard`).
///
/// Apple's `SMAppService.daemon(plistName:)` expects the corresponding plist to
/// remain in `Contents/Library/LaunchDaemons/` for status lookup and
/// `unregister()`. Keep this file together with
/// `Resources/io.github.oiloil.NotchNotes.SleepGuard.plist` (and its copy step
/// in `Scripts/package-app.sh`) for this transition release only; once existing
/// users have upgraded, all three can be deleted cleanly.
///
/// Rules:
/// - Never calls `register()`.
/// - Never alters `pmset` / `SleepDisabled`.
/// - Never shows UI, prompts for passwords, or blocks app startup.
@MainActor
final class LegacySleepGuardCleaner {
    nonisolated static let plistName = "io.github.oiloil.NotchNotes.SleepGuard.plist"
    nonisolated static let completedKey = "notchNotes.legacySleepGuardUnregisteredV1"

    nonisolated private static let logger = Logger(
        subsystem: "io.github.oiloil.NotchNotes",
        category: "LegacySleepGuardCleanup"
    )

    private enum CleanupOutcome: Sendable {
        case completed
        case retryNextLaunch
        case skipped
    }

    private let defaults: UserDefaults
    private let serviceFactory: @Sendable () -> any LegacySleepDaemonUnregistering
    private let isPackagedBundleWithPlist: @Sendable () -> Bool
    private var hasAttemptedThisLaunch = false
    private var inFlightTask: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        serviceFactory: (@Sendable () -> any LegacySleepDaemonUnregistering)? = nil,
        isPackagedBundleWithPlist: (@Sendable () -> Bool)? = nil
    ) {
        self.defaults = defaults
        self.serviceFactory = serviceFactory ?? {
            LiveLegacySleepDaemonService(plistName: Self.plistName)
        }
        self.isPackagedBundleWithPlist = isPackagedBundleWithPlist ?? Self.defaultIsPackagedBundleWithPlist
    }

    func scheduleCleanupIfNeeded() {
        guard !hasAttemptedThisLaunch, inFlightTask == nil else { return }
        guard !defaults.bool(forKey: Self.completedKey) else {
            hasAttemptedThisLaunch = true
            return
        }
        hasAttemptedThisLaunch = true
        let checkEligible = isPackagedBundleWithPlist
        let makeService = serviceFactory
        inFlightTask = Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                await Self.performUnregisterIfNeeded(
                    isPackagedBundleWithPlist: checkEligible,
                    serviceFactory: makeService
                )
            }.value
            guard let self else { return }
            if outcome == .completed {
                self.defaults.set(true, forKey: Self.completedKey)
            }
            self.inFlightTask = nil
        }
    }

    func runCleanupIfNeeded() async {
        scheduleCleanupIfNeeded()
        await inFlightTask?.value
    }

    nonisolated private static func defaultIsPackagedBundleWithPlist() -> Bool {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return false }
        let plistURL = bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(plistName)")
        return FileManager.default.fileExists(atPath: plistURL.path)
    }

    nonisolated private static func performUnregisterIfNeeded(
        isPackagedBundleWithPlist: @Sendable () -> Bool,
        serviceFactory: @Sendable () -> any LegacySleepDaemonUnregistering
    ) async -> CleanupOutcome {
        guard isPackagedBundleWithPlist() else { return .skipped }

        let service = serviceFactory()
        switch service.status {
        case .notRegistered:
            return .completed
        case .enabled, .requiresApproval:
            do {
                try await service.unregister()
                logger.info("Unregistered legacy SleepGuard daemon.")
                return .completed
            } catch {
                let nsError = error as NSError
                if isAlreadyUnregisteredError(nsError) {
                    return .completed
                }
                logger.error(
                    "Failed to unregister legacy SleepGuard daemon (will retry next launch): domain=\(nsError.domain, privacy: .public) code=\(nsError.code) error=\(nsError.localizedDescription, privacy: .public)"
                )
                return .retryNextLaunch
            }
        case .notFound:
            logger.info("Legacy SleepGuard daemon status is notFound; will recheck next launch.")
            return .retryNextLaunch
        @unknown default:
            return .retryNextLaunch
        }
    }

    nonisolated private static func isAlreadyUnregisteredError(_ error: NSError) -> Bool {
        error.domain == "SMAppServiceErrorDomain" && error.code == Int(kSMErrorJobNotFound)
    }
}

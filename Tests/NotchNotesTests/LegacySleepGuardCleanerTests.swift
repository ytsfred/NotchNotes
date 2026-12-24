import Foundation
import ServiceManagement
import Testing
@testable import NotchNotes

private final class FakeLegacySleepDaemonService: LegacySleepDaemonUnregistering, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: SMAppService.Status
    private var _unregisterError: Error?
    private var _statusReadCount = 0
    private var _unregisterCallCount = 0
    private var _unregisterCalledOnMainThread: Bool?
    private var _statusReadOnMainThread: Bool?

    init(status: SMAppService.Status, unregisterError: Error? = nil) {
        self._status = status
        self._unregisterError = unregisterError
    }

    var status: SMAppService.Status {
        lock.withLock {
            _statusReadCount += 1
            _statusReadOnMainThread = Thread.isMainThread
            return _status
        }
    }

    func setStatus(_ newStatus: SMAppService.Status) {
        lock.withLock { _status = newStatus }
    }

    func setUnregisterError(_ error: Error?) {
        lock.withLock { _unregisterError = error }
    }

    var statusReadCount: Int {
        lock.withLock { _statusReadCount }
    }

    var unregisterCallCount: Int {
        lock.withLock { _unregisterCallCount }
    }

    var unregisterCalledOnMainThread: Bool? {
        lock.withLock { _unregisterCalledOnMainThread }
    }

    var statusReadOnMainThread: Bool? {
        lock.withLock { _statusReadOnMainThread }
    }

    func unregister() async throws {
        let errorToThrow: Error? = lock.withLock {
            _unregisterCallCount += 1
            _unregisterCalledOnMainThread = Thread.isMainThread
            if let error = _unregisterError {
                return error
            }
            _status = .notRegistered
            return nil
        }
        if let errorToThrow {
            throw errorToThrow
        }
    }
}

@MainActor
@Suite(.serialized)
struct LegacySleepGuardCleanerTests {
    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let suite = "NotchNotesTests.LegacySleepGuardCleaner.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, { UserDefaults.removeTestSuiteAndPlist(named: suite) })
    }

    @Test func notRegisteredMarksCompletedWithoutUnregisteringAndSkipsFutureLaunches() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let service = FakeLegacySleepDaemonService(status: .notRegistered)
        let firstLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await firstLaunch.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 0)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)

        // Next launch must not query or unregister again.
        let secondLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )
        await secondLaunch.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 0)
    }

    @Test func enabledDaemonIsUnregisteredOffMainThreadAndMarkedCompleted() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let service = FakeLegacySleepDaemonService(status: .enabled)
        let cleaner = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await cleaner.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 1)
        #expect(service.statusReadOnMainThread == false)
        #expect(service.unregisterCalledOnMainThread == false)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)

        // Subsequent launch must not repeat cleanup.
        let nextLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )
        await nextLaunch.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 1)
    }

    @Test func requiresApprovalDaemonIsUnregisteredAndMarkedCompleted() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let service = FakeLegacySleepDaemonService(status: .requiresApproval)
        let cleaner = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await cleaner.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 1)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)
    }

    @Test func unregisterFailureRetriesOnNextLaunchAndStopsOnceSucceeded() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let transientError = NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorInternalFailure))
        let service = FakeLegacySleepDaemonService(status: .enabled, unregisterError: transientError)
        let firstLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await firstLaunch.runCleanupIfNeeded()
        #expect(service.unregisterCallCount == 1)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == false)

        // Calling again within the same launch must only attempt once.
        await firstLaunch.runCleanupIfNeeded()
        #expect(service.unregisterCallCount == 1)

        // Next launch retries and marks completed once unregister succeeds.
        service.setUnregisterError(nil)
        let secondLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )
        await secondLaunch.runCleanupIfNeeded()
        #expect(service.unregisterCallCount == 2)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)

        // Third launch skips completely.
        let thirdLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )
        await thirdLaunch.runCleanupIfNeeded()
        #expect(service.unregisterCallCount == 2)
    }

    @Test func jobNotFoundDuringUnregisterIsTreatedAsAlreadyCleaned() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let notFoundError = NSError(domain: "SMAppServiceErrorDomain", code: Int(kSMErrorJobNotFound))
        let service = FakeLegacySleepDaemonService(status: .enabled, unregisterError: notFoundError)
        let cleaner = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await cleaner.runCleanupIfNeeded()
        #expect(service.unregisterCallCount == 1)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)
    }

    @Test func alreadyCompletedFlagSkipsServiceCompletely() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        defaults.set(true, forKey: LegacySleepGuardCleaner.completedKey)
        let service = FakeLegacySleepDaemonService(status: .enabled)
        let cleaner = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await cleaner.runCleanupIfNeeded()
        #expect(service.statusReadCount == 0)
        #expect(service.unregisterCallCount == 0)
    }

    @Test func unpackagedEnvironmentSkipsWithoutMarkingCompleted() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let service = FakeLegacySleepDaemonService(status: .enabled)
        let cleaner = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { false }
        )

        await cleaner.runCleanupIfNeeded()
        #expect(service.statusReadCount == 0)
        #expect(service.unregisterCallCount == 0)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == false)
    }

    @Test func notFoundStatusDoesNotUnregisterAndAllowsNextLaunchRetry() async {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }

        let service = FakeLegacySleepDaemonService(status: .notFound)
        let firstLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )

        await firstLaunch.runCleanupIfNeeded()
        #expect(service.statusReadCount == 1)
        #expect(service.unregisterCallCount == 0)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == false)

        service.setStatus(.requiresApproval)
        let secondLaunch = LegacySleepGuardCleaner(
            defaults: defaults,
            serviceFactory: { service },
            isPackagedBundleWithPlist: { true }
        )
        await secondLaunch.runCleanupIfNeeded()
        #expect(service.statusReadCount == 2)
        #expect(service.unregisterCallCount == 1)
        #expect(defaults.bool(forKey: LegacySleepGuardCleaner.completedKey) == true)
    }
}

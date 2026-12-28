import AppKit
import Carbon.HIToolbox
import Combine

/// 番茄钟全局快捷键定义。所有键位与菜单展示统一从这里读取，改键只需调整 `defaultToggle`。
struct FocusHotkeySpec: Equatable, Sendable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
    let keyEquivalent: String
    let cocoaModifiers: NSEvent.ModifierFlags
    let displaySymbol: String

    /// 默认集中键位：⌃⌥T（Control + Option + T）。
    static let defaultToggle = FocusHotkeySpec(
        keyCode: UInt32(kVK_ANSI_T),
        carbonModifiers: UInt32(controlKey | optionKey),
        keyEquivalent: "t",
        cocoaModifiers: [.control, .option],
        displaySymbol: "⌃⌥T"
    )
}

enum FocusHotkeyRegistrationStatus: Equatable, Sendable {
    case notAttempted
    case registered
    case failed(OSStatus)
}

enum FocusHotkeyRegisterOutcome {
    case registered(() -> Void)
    case failed(OSStatus)
}

/// 基于 Carbon `RegisterEventHotKey` 的全局快捷键注册器：
/// 无需辅助功能权限，前台处于任何应用都能直接触发，且不会把按键透传给当前编辑器。
@MainActor
final class FocusHotkeyController: ObservableObject {
    typealias RegisterBackend = (
        _ spec: FocusHotkeySpec,
        _ onTrigger: @escaping @MainActor () -> Void
    ) -> FocusHotkeyRegisterOutcome

    let spec: FocusHotkeySpec
    private let onTrigger: @MainActor () -> Void
    private let registerBackend: RegisterBackend
    private var unregisterCleanup: (() -> Void)?

    @Published private(set) var status: FocusHotkeyRegistrationStatus = .notAttempted

    var isRegistered: Bool {
        status == .registered
    }

    var registrationFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    private static let hotKeySignature: OSType = 0x4E4E_4643 // 'NNFC'
    private static let hotKeyIDValue: UInt32 = 1

    init(
        spec: FocusHotkeySpec = .defaultToggle,
        registerBackend: RegisterBackend? = nil,
        onTrigger: @escaping @MainActor () -> Void
    ) {
        self.spec = spec
        self.onTrigger = onTrigger
        self.registerBackend = registerBackend ?? Self.defaultCarbonRegisterBackend
    }

    @discardableResult
    func register() -> Bool {
        guard !isRegistered else { return true }
        switch registerBackend(spec, { [weak self] in
            self?.dispatchTrigger()
        }) {
        case let .registered(cleanup):
            unregisterCleanup = cleanup
            status = .registered
            return true
        case let .failed(errorStatus):
            unregisterCleanup = nil
            status = .failed(errorStatus)
            return false
        }
    }

    func unregister() {
        unregisterCleanup?()
        unregisterCleanup = nil
        status = .notAttempted
    }

    func dispatchTrigger() {
        onTrigger()
    }

    private final class CallbackBox {
        let onTrigger: @MainActor () -> Void
        init(onTrigger: @escaping @MainActor () -> Void) {
            self.onTrigger = onTrigger
        }
    }

    private static func defaultCarbonRegisterBackend(
        spec: FocusHotkeySpec,
        onTrigger: @escaping @MainActor () -> Void
    ) -> FocusHotkeyRegisterOutcome {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let box = CallbackBox(onTrigger: onTrigger)
        let boxPointer = Unmanaged.passRetained(box).toOpaque()
        var handler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let sizeStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard sizeStatus == noErr,
                      hotKeyID.signature == FocusHotkeyController.hotKeySignature,
                      hotKeyID.id == FocusHotkeyController.hotKeyIDValue else {
                    return OSStatus(eventNotHandledErr)
                }
                let callbackBox = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    callbackBox.onTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            boxPointer,
            &handler
        )
        guard installStatus == noErr, let handler else {
            Unmanaged<CallbackBox>.fromOpaque(boxPointer).release()
            return .failed(installStatus)
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.hotKeyIDValue
        )
        var hotKeyRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            spec.keyCode,
            spec.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard registerStatus == noErr, let hotKeyRef else {
            RemoveEventHandler(handler)
            Unmanaged<CallbackBox>.fromOpaque(boxPointer).release()
            return .failed(registerStatus)
        }

        let cleanup: () -> Void = {
            UnregisterEventHotKey(hotKeyRef)
            RemoveEventHandler(handler)
            Unmanaged<CallbackBox>.fromOpaque(boxPointer).release()
        }
        return .registered(cleanup)
    }
}

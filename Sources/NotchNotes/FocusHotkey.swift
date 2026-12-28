import AppKit
import Carbon.HIToolbox

/// 番茄钟全局快捷键定义。所有键位与菜单展示统一从这里读取，改键只需调整 `defaultToggle`。
struct FocusHotkeySpec: Equatable, Sendable {
    let keyCode: UInt32
    let carbonModifiers: UInt32
    let keyEquivalent: String
    let cocoaModifiers: NSEvent.ModifierFlags
    let displaySymbol: String

    /// 默认集中键位：⌃⌥T（与本应用、macOS 系统及常见窗口管理器/编辑器均无冲突）。
    static let defaultToggle = FocusHotkeySpec(
        keyCode: UInt32(kVK_ANSI_T),
        carbonModifiers: UInt32(controlKey | optionKey),
        keyEquivalent: "t",
        cocoaModifiers: [.control, .option],
        displaySymbol: "⌃⌥T"
    )
}

/// 基于 Carbon `RegisterEventHotKey` 的全局快捷键注册器：
/// 无需辅助功能权限，前台处于任何应用都能直接触发，且不会把按键透传给当前编辑器。
@MainActor
final class FocusHotkeyController {
    let spec: FocusHotkeySpec
    private let onTrigger: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private(set) var isRegistered = false

    private static let hotKeySignature: OSType = 0x4E4E_4643 // 'NNFC'
    private static let hotKeyIDValue: UInt32 = 1

    init(
        spec: FocusHotkeySpec = .defaultToggle,
        onTrigger: @escaping @MainActor () -> Void
    ) {
        self.spec = spec
        self.onTrigger = onTrigger
    }

    @discardableResult
    func register() -> Bool {
        guard !isRegistered else { return true }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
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
                let controller = Unmanaged<FocusHotkeyController>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    controller.dispatchTrigger()
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPointer,
            &handler
        )
        guard installStatus == noErr, let handler else {
            return false
        }

        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.hotKeyIDValue
        )
        var ref: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            spec.keyCode,
            spec.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard registerStatus == noErr, let ref else {
            RemoveEventHandler(handler)
            return false
        }

        eventHandlerRef = handler
        hotKeyRef = ref
        isRegistered = true
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        isRegistered = false
    }

    func dispatchTrigger() {
        onTrigger()
    }
}

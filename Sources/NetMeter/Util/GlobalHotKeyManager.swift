import Carbon.HIToolbox
import Foundation

/// A10 全局快捷键管理器（采用 macOS 原生 Carbon RegisterEventHotKey，无需辅助功能权限即可响应 ⌥⌘N）
@MainActor
final class GlobalHotKeyManager: ObservableObject {
    struct Preset: Identifiable, Equatable {
        var id: String { label }
        let label: String
        let keyCode: UInt32
        let modifiers: UInt32
    }

    static let presets: [Preset] = [
        Preset(label: "⌥⌘N（默认）", keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(cmdKey | optionKey)),
        Preset(label: "⌃⌥N", keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(controlKey | optionKey)),
        Preset(label: "⌃⌥M", keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey)),
        Preset(label: "⌥⌘M", keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(cmdKey | optionKey)),
    ]

    static let shared = GlobalHotKeyManager()

    @Published private(set) var registrationFailed: Bool = false
    var onHotKeyPressed: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    private init() {
        installHandlerIfNeeded()
    }

    func apply(enabled: Bool, keyCode: UInt32, modifiers: UInt32) {
        unregister()
        guard enabled else {
            registrationFailed = false
            return
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4E4D5452), id: 1) // 'NMTR'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
            registrationFailed = false
        } else {
            registrationFailed = true
        }
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let callback: EventHandlerUPP = { _, _, _ in
            DispatchQueue.main.async {
                GlobalHotKeyManager.shared.onHotKeyPressed?()
            }
            return noErr
        }
        var handler: EventHandlerRef?
        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &handler
        )
        eventHandlerRef = handler
    }

    static func displayString(keyCode: UInt32, modifiers: UInt32) -> String {
        if let hit = presets.first(where: { $0.keyCode == keyCode && $0.modifiers == modifiers }) {
            return hit.label
        }
        var mods = ""
        if (modifiers & UInt32(controlKey)) != 0 { mods += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { mods += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { mods += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { mods += "⌘" }
        let keyName: String
        switch Int(keyCode) {
        case kVK_ANSI_N: keyName = "N"
        case kVK_ANSI_M: keyName = "M"
        default: keyName = "Key(\(keyCode))"
        }
        return "\(mods)\(keyName)"
    }
}

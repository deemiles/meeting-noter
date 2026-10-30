import AppKit
import Carbon.HIToolbox

/// A key combination for the global start/stop hotkey, stored in Carbon terms so it can
/// be handed straight to RegisterEventHotKey.
struct HotKey: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    /// Captured when the shortcut is recorded: a key's printed character depends on the
    /// keyboard layout, which Carbon key codes alone cannot tell us later.
    var display: String

    private static let defaultsKey = "recordHotKey"

    /// None by default: a global shortcut steals the combination from every other app,
    /// so it is something the user opts into, not something we pick for them.
    static func load() -> HotKey? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(HotKey.self, from: data)
    }

    static func save(_ hotKey: HotKey?) {
        if let hotKey, let data = try? JSONEncoder().encode(hotKey) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
        }
    }

    /// Builds a hotkey from a key press, or nil when the press makes a poor global
    /// shortcut — a bare letter would fire every time the user types it anywhere.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = Int(event.keyCode)
        let isFunctionKey = Self.functionKeyNames[keyCode] != nil
        guard isFunctionKey || !flags.intersection([.command, .control, .option]).isEmpty else {
            return nil
        }

        var carbon: UInt32 = 0
        var symbols = ""
        if flags.contains(.control) { carbon |= UInt32(controlKey); symbols += "⌃" }
        if flags.contains(.option) { carbon |= UInt32(optionKey); symbols += "⌥" }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey); symbols += "⇧" }
        if flags.contains(.command) { carbon |= UInt32(cmdKey); symbols += "⌘" }

        let key = Self.functionKeyNames[keyCode]
            ?? Self.specialKeyNames[keyCode]
            ?? (event.charactersIgnoringModifiers ?? "").uppercased()
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        self.keyCode = UInt32(keyCode)
        self.carbonModifiers = carbon
        self.display = symbols + key
    }

    private static let functionKeyNames: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15",
        kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    private static let specialKeyNames: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_ForwardDelete: "⌦",
    ]
}

/// Global hotkey via Carbon RegisterEventHotKey — needs no Accessibility permission.
final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let callback: () -> Void

    init(callback: @escaping () -> Void) {
        self.callback = callback

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue().callback()
                return noErr
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
    }

    /// Replaces the registered combination; nil just unregisters. Returns false when
    /// macOS refuses the combination, usually because another app already holds it.
    @discardableResult
    func register(_ hotKey: HotKey?) -> Bool {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        guard let hotKey else { return true }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4D4E_5452), id: 1) // 'MNTR'
        let status = RegisterEventHotKey(
            hotKey.keyCode,
            hotKey.carbonModifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )
        return status == noErr
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

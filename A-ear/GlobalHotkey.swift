import AearCore
import AppKit
import Carbon.HIToolbox
import Foundation

extension HotkeyBinding {
    /// Option-Command-R: start and pause recording.
    static var toggleRecording: HotkeyBinding {
        HotkeyBinding(keyCode: UInt32(kVK_ANSI_R), modifiers: [.option, .command])
    }

    /// Option-Command-N: pop up floating Quick Note bar anywhere on macOS.
    static var quickNote: HotkeyBinding {
        HotkeyBinding(keyCode: UInt32(kVK_ANSI_N), modifiers: [.option, .command])
    }

    /// "⌥⌘R".
    var label: String {
        symbol + (Self.keyNames[Int(keyCode)] ?? "键 \(keyCode)")
    }

    /// Converts an `NSEvent` key press into a global `HotkeyBinding`, rejecting bare modifiers
    /// and plain letter typing without `⌘`/`⌥`/`⌃` (unless a function key F1–F12).
    static func from(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> HotkeyBinding? {
        let bareModifierCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        guard !bareModifierCodes.contains(keyCode) else { return nil }
        var mods: HotkeyModifiers = []
        if modifierFlags.contains(.command) { mods.insert(.command) }
        if modifierFlags.contains(.option) { mods.insert(.option) }
        if modifierFlags.contains(.control) { mods.insert(.control) }
        if modifierFlags.contains(.shift) { mods.insert(.shift) }

        let functionKeyCodes: Set<Int> = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
        ]
        let hasPrimaryModifier = mods.contains(.command) || mods.contains(.option) || mods.contains(.control)
        guard hasPrimaryModifier || functionKeyCodes.contains(Int(keyCode)) else { return nil }
        return HotkeyBinding(keyCode: UInt32(keyCode), modifiers: mods)
    }

    private static let keyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
        kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
        kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_Space: "空格", kVK_Return: "回车", kVK_Tab: "Tab", kVK_Delete: "删除", kVK_Escape: "Esc",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]
}

/// A system-wide shortcut registered with Carbon. It needs no Accessibility permission —
/// unlike listening to key events — and supports multiple concurrent hotkeys.
final class GlobalHotkey {
    private static let signature = OSType(0x41_45_52_20) // 'AER '
    private static var nextID: UInt32 = 1
    private static var actions: [UInt32: @Sendable () -> Void] = [:]
    private static var sharedHandler: EventHandlerRef?
    private static var eventTypes = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]

    private let keyCode: UInt32
    private let modifiers: UInt32
    private let hotkeyID: UInt32
    private var reference: EventHotKeyRef?

    init(binding: HotkeyBinding) {
        keyCode = binding.keyCode
        var carbon: UInt32 = 0
        if binding.modifiers.contains(.command) { carbon |= UInt32(cmdKey) }
        if binding.modifiers.contains(.shift) { carbon |= UInt32(shiftKey) }
        if binding.modifiers.contains(.option) { carbon |= UInt32(optionKey) }
        if binding.modifiers.contains(.control) { carbon |= UInt32(controlKey) }
        modifiers = carbon
        hotkeyID = Self.nextID
        Self.nextID += 1
    }

    private static func ensureHandlerInstalled() -> Bool {
        if sharedHandler != nil { return true }
        var handler: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return noErr }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if err == noErr, hkID.signature == GlobalHotkey.signature {
                GlobalHotkey.actions[hkID.id]?()
            }
            return noErr
        }, 1, &Self.eventTypes, nil, &handler)
        guard status == noErr else { return false }
        sharedHandler = handler
        return true
    }

    /// False when another app already uses this key combination.
    @discardableResult
    func register(action: @escaping @Sendable () -> Void) -> Bool {
        unregister()
        guard Self.ensureHandlerInstalled() else { return false }
        Self.actions[hotkeyID] = action
        let id = EventHotKeyID(signature: Self.signature, id: hotkeyID)
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &reference)
        guard status == noErr else {
            unregister()
            return false
        }
        self.reference = reference
        return true
    }

    func unregister() {
        if let reference { UnregisterEventHotKey(reference) }
        reference = nil
        Self.actions.removeValue(forKey: hotkeyID)
    }

    deinit {
        unregister()
    }
}

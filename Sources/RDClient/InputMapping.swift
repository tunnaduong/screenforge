import Foundation
import RDProtocol

/// Decides which key combinations stay with the local app instead of going to the remote.
///
/// Editing shortcuts (⌘C, ⌘V, ⌘Z…) are always forwarded — that is what users expect when working
/// on the remote. App/window-management shortcuts stay local by default so the user never quits or
/// hides the *remote* app by accident (or vice versa); this can be changed in Settings → Input.
public struct KeyboardShortcutPolicy: Sendable, Equatable {
    public struct Combo: Sendable, Hashable {
        public let usage: UInt16
        public let modifiers: ModifierFlags
        public init(usage: UInt16, modifiers: ModifierFlags) {
            self.usage = usage
            self.modifiers = modifiers
        }
    }

    /// Always handled locally (session controls).
    public static let reservedLocal: Set<Combo> = [
        Combo(usage: 0x09, modifiers: [.command, .control]), // ⌃⌘F full screen
        Combo(usage: 0x29, modifiers: [.command, .option, .control]), // ⌃⌥⌘⎋ release & disconnect
    ]

    /// App-level shortcuts that stay local unless `forwardAppShortcuts` is enabled.
    public static let appShortcuts: Set<Combo> = [
        Combo(usage: 0x14, modifiers: .command), // ⌘Q
        Combo(usage: 0x1A, modifiers: .command), // ⌘W
        Combo(usage: 0x0B, modifiers: .command), // ⌘H
        Combo(usage: 0x10, modifiers: .command), // ⌘M
        Combo(usage: 0x36, modifiers: .command), // ⌘,
    ]

    public var forwardAppShortcuts: Bool

    public init(forwardAppShortcuts: Bool = false) {
        self.forwardAppShortcuts = forwardAppShortcuts
    }

    /// Modifiers that matter for shortcut matching (ignores Caps Lock and Fn).
    static func significant(_ m: ModifierFlags) -> ModifierFlags {
        m.intersection([.command, .control, .option, .shift])
    }

    public func handlesLocally(usage: UInt16, modifiers: ModifierFlags) -> Bool {
        let combo = Combo(usage: usage, modifiers: Self.significant(modifiers))
        if Self.reservedLocal.contains(combo) { return true }
        if !forwardAppShortcuts, Self.appShortcuts.contains(combo) { return true }
        return false
    }
}

#if os(macOS)
import AppKit

/// NSEvent → protocol mapping (macOS client).
public enum MacInputMapper {
    public static func modifiers(_ flags: NSEvent.ModifierFlags) -> ModifierFlags {
        var m: ModifierFlags = []
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.function) { m.insert(.function) }
        if flags.contains(.capsLock) { m.insert(.capsLock) }
        return m
    }

    /// Whether the modifier key `keyCode` is now pressed, given the event's flags.
    /// Uses device-dependent bits so left/right keys are distinguished.
    public static func isModifierPressed(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let raw = flags.rawValue
        switch keyCode {
        case 0x38: return raw & 0x0000_0002 != 0 // left shift (NX_DEVICELSHIFTKEYMASK)
        case 0x3C: return raw & 0x0000_0004 != 0 // right shift
        case 0x3B: return raw & 0x0000_0001 != 0 // left control
        case 0x3E: return raw & 0x0000_2000 != 0 // right control
        case 0x3A: return raw & 0x0000_0020 != 0 // left option
        case 0x3D: return raw & 0x0000_0040 != 0 // right option
        case 0x37: return raw & 0x0000_0008 != 0 // left command
        case 0x36: return raw & 0x0000_0010 != 0 // right command
        case 0x3F: return flags.contains(.function)
        case 0x39: return flags.contains(.capsLock)
        default: return false
        }
    }

    public static func mouseButton(forButtonNumber number: Int) -> MouseButton {
        switch number {
        case 0: .left
        case 1: .right
        case 3: .back
        case 4: .forward
        default: .middle
        }
    }

    public static func scrollPhase(_ event: NSEvent) -> ScrollPhase {
        if !event.momentumPhase.isEmpty { return .momentum }
        if event.phase.contains(.began) { return .began }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { return .ended }
        if event.phase.contains(.changed) { return .changed }
        return .none
    }
}
#endif

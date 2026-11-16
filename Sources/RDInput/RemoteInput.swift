import Foundation

public enum MouseButton: UInt8, Sendable, CaseIterable {
    case left, right, middle, back, forward
}

/// Platform-neutral modifier state.
public struct ModifierFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = ModifierFlags(rawValue: 1 << 0)
    public static let control = ModifierFlags(rawValue: 1 << 1)
    /// Option on macOS, Alt elsewhere.
    public static let option = ModifierFlags(rawValue: 1 << 2)
    /// Command on macOS, Windows/Super key elsewhere.
    public static let command = ModifierFlags(rawValue: 1 << 3)
    public static let function = ModifierFlags(rawValue: 1 << 4)
    public static let capsLock = ModifierFlags(rawValue: 1 << 5)
}

/// A physical key transition.
public struct KeyInput: Sendable, Equatable {
    /// USB HID usage (page 0x07), see `HIDUsage`. Identifies the physical key.
    public var usage: UInt16
    /// Characters the key produces with Shift applied but other modifiers ignored
    /// (`NSEvent.charactersIgnoringModifiers` / `UIKey.charactersIgnoringModifiers`).
    /// Protocols such as VNC that send symbols rather than scan codes use this for printable keys.
    public var characters: String?
    public var isDown: Bool
    public var modifiers: ModifierFlags

    public init(usage: UInt16, characters: String?, isDown: Bool, modifiers: ModifierFlags) {
        self.usage = usage
        self.characters = characters
        self.isDown = isDown
        self.modifiers = modifiers
    }
}

/// Input sent from the local device to the remote computer, independent of the protocol.
///
/// Pointer coordinates are **normalized** (0…1) over the remote desktop, so input code never
/// depends on remote resolution and resolution changes are harmless.
public enum RemoteInput: Sendable, Equatable {
    case pointerMove(x: Double, y: Double)
    case pointerButton(MouseButton, isDown: Bool, x: Double, y: Double)
    /// Content-movement deltas as reported by the local OS (natural-scrolling preference already
    /// applied). Positive `dy` moves content down (= scroll towards the top).
    /// `isPrecise`: deltas are points (trackpad); otherwise lines (mouse wheel).
    case scroll(dx: Double, dy: Double, isPrecise: Bool)
    case key(KeyInput)
    /// Text typed via a virtual keyboard / IME commit.
    case text(String)
    /// Release every key and button (focus lost, session ending).
    case releaseAll
}

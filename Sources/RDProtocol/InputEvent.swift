import Foundation

public enum MouseButton: UInt8, Sendable, CaseIterable {
    case left = 0
    case right = 1
    case middle = 2
    case back = 3
    case forward = 4
}

public enum ScrollPhase: UInt8, Sendable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case momentum = 4
}

/// Platform-neutral modifier state.
public struct ModifierFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = ModifierFlags(rawValue: 1 << 0)
    public static let control = ModifierFlags(rawValue: 1 << 1)
    /// Option on macOS, Alt on Windows/Linux.
    public static let option = ModifierFlags(rawValue: 1 << 2)
    /// Command on macOS, Windows/Super key elsewhere.
    public static let command = ModifierFlags(rawValue: 1 << 3)
    public static let function = ModifierFlags(rawValue: 1 << 4)
    public static let capsLock = ModifierFlags(rawValue: 1 << 5)
}

/// Input from client to agent.
///
/// Pointer coordinates are **normalized** (0…1) relative to the currently streamed display, so the
/// client never needs to know the host's point/pixel geometry and resolution changes are harmless.
/// Keys are identified by USB HID usage IDs (page 0x07) — see `HIDUsage` — so any client can drive
/// any agent OS.
public enum InputEvent: Sendable, Equatable, WireCodable {
    case mouseMove(x: Float, y: Float)
    case mouseButton(button: MouseButton, isDown: Bool, x: Float, y: Float, clickCount: UInt8)
    /// Deltas in points (precise) or lines (non-precise). Positive `dy` scrolls content down
    /// (i.e. the "natural" convention is resolved on the client).
    case scroll(dx: Float, dy: Float, isPrecise: Bool, phase: ScrollPhase)
    case key(usage: UInt16, isDown: Bool, modifiers: ModifierFlags)
    /// Unicode text that bypasses key mapping (virtual keyboards, IME commit, paste-as-typing).
    case text(String)
    /// Releases every pressed key/button on the agent (sent when the client loses focus).
    case releaseAll

    private enum Kind: UInt8 {
        case mouseMove = 0, mouseButton = 1, scroll = 2, key = 3, text = 4, releaseAll = 5
    }

    public func encode(to w: inout BinaryWriter) {
        switch self {
        case let .mouseMove(x, y):
            w.write(Kind.mouseMove.rawValue); w.write(x); w.write(y)
        case let .mouseButton(button, isDown, x, y, clickCount):
            w.write(Kind.mouseButton.rawValue); w.write(button.rawValue); w.write(isDown)
            w.write(x); w.write(y); w.write(clickCount)
        case let .scroll(dx, dy, isPrecise, phase):
            w.write(Kind.scroll.rawValue); w.write(dx); w.write(dy); w.write(isPrecise); w.write(phase.rawValue)
        case let .key(usage, isDown, modifiers):
            w.write(Kind.key.rawValue); w.write(usage); w.write(isDown); w.write(modifiers.rawValue)
        case let .text(s):
            w.write(Kind.text.rawValue); w.write(s)
        case .releaseAll:
            w.write(Kind.releaseAll.rawValue)
        }
    }

    public init(from r: inout BinaryReader) throws {
        switch try r.readEnum(Kind.self, field: "input.kind") {
        case .mouseMove:
            self = .mouseMove(x: try r.readFloat(), y: try r.readFloat())
        case .mouseButton:
            self = .mouseButton(
                button: try r.readEnum(MouseButton.self, field: "button"),
                isDown: try r.readBool(),
                x: try r.readFloat(),
                y: try r.readFloat(),
                clickCount: try r.readUInt8()
            )
        case .scroll:
            self = .scroll(
                dx: try r.readFloat(),
                dy: try r.readFloat(),
                isPrecise: try r.readBool(),
                phase: try r.readEnum(ScrollPhase.self, field: "phase")
            )
        case .key:
            self = .key(usage: try r.readUInt16(), isDown: try r.readBool(), modifiers: ModifierFlags(rawValue: try r.readUInt8()))
        case .text:
            self = .text(try r.readString())
        case .releaseAll:
            self = .releaseAll
        }
    }
}

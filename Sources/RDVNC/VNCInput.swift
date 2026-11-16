import Foundation
import RDInput

/// Maps protocol-neutral input to RFB key/pointer messages.
public enum VNCKeysym {
    /// X11 keysyms for non-printing keys, by HID usage.
    static let special: [UInt16: UInt32] = {
        var t: [UInt16: UInt32] = [
            0x28: 0xFF0D, // Return
            0x29: 0xFF1B, // Escape
            0x2A: 0xFF08, // BackSpace
            0x2B: 0xFF09, // Tab
            0x2C: 0x0020, // space
            0x39: 0xFFE5, // Caps_Lock
            0x46: 0xFF61, // Print
            0x47: 0xFF14, // Scroll_Lock
            0x48: 0xFF13, // Pause
            0x49: 0xFF63, // Insert (Help on Mac keyboards)
            0x4A: 0xFF50, // Home
            0x4B: 0xFF55, // Page_Up
            0x4C: 0xFFFF, // Delete (forward)
            0x4D: 0xFF57, // End
            0x4E: 0xFF56, // Page_Down
            0x4F: 0xFF53, // Right
            0x50: 0xFF51, // Left
            0x51: 0xFF54, // Down
            0x52: 0xFF52, // Up
            0x53: 0xFF7F, // Num_Lock / Clear
            0x54: 0xFFAF, // KP_Divide
            0x55: 0xFFAA, // KP_Multiply
            0x56: 0xFFAD, // KP_Subtract
            0x57: 0xFFAB, // KP_Add
            0x58: 0xFF8D, // KP_Enter
            0x62: 0xFFB0, // KP_0
            0x63: 0xFFAE, // KP_Decimal
            0x65: 0xFF67, // Menu
            0x67: 0xFFBD, // KP_Equal
            0xE0: 0xFFE3, // Control_L
            0xE1: 0xFFE1, // Shift_L
            0xE2: 0xFFE9, // Alt_L   (Option)
            0xE3: 0xFFEB, // Super_L (Command)
            0xE4: 0xFFE4, // Control_R
            0xE5: 0xFFE2, // Shift_R
            0xE6: 0xFFEA, // Alt_R
            0xE7: 0xFFEC, // Super_R
        ]
        for i in 0..<12 { t[0x3A + UInt16(i)] = 0xFFBE + UInt32(i) } // F1–F12
        for i in 0..<12 { t[0x68 + UInt16(i)] = 0xFFCA + UInt32(i) } // F13–F24
        for i in 0..<9 { t[0x59 + UInt16(i)] = 0xFFB1 + UInt32(i) } // KP_1–KP_9
        return t
    }()

    /// US-layout fallback when the platform gives no characters for a key.
    static let usLayout: [UInt16: (UInt32, UInt32)] = {
        var t: [UInt16: (UInt32, UInt32)] = [:]
        for i in 0..<26 { t[0x04 + UInt16(i)] = (0x61 + UInt32(i), 0x41 + UInt32(i)) }
        let digits: [(UInt32, UInt32)] = [(0x31, 0x21), (0x32, 0x40), (0x33, 0x23), (0x34, 0x24), (0x35, 0x25),
                                          (0x36, 0x5E), (0x37, 0x26), (0x38, 0x2A), (0x39, 0x28), (0x30, 0x29)]
        for (i, d) in digits.enumerated() { t[0x1E + UInt16(i)] = d }
        let punct: [(UInt16, UInt32, UInt32)] = [
            (0x2D, 0x2D, 0x5F), (0x2E, 0x3D, 0x2B), (0x2F, 0x5B, 0x7B), (0x30, 0x5D, 0x7D), (0x31, 0x5C, 0x7C),
            (0x33, 0x3B, 0x3A), (0x34, 0x27, 0x22), (0x35, 0x60, 0x7E), (0x36, 0x2C, 0x3C), (0x37, 0x2E, 0x3E), (0x38, 0x2F, 0x3F),
        ]
        for p in punct { t[p.0] = (p.1, p.2) }
        return t
    }()

    /// Keysym for a Unicode scalar (Latin-1 maps directly, everything else via 0x0100xxxx).
    public static func keysym(for scalar: Unicode.Scalar) -> UInt32? {
        let v = scalar.value
        switch v {
        case 0x0D, 0x0A: return 0xFF0D
        case 0x09: return 0xFF09
        case 0x08, 0x7F: return 0xFF08
        case 0x1B: return 0xFF1B
        case 0x20...0x7E, 0xA0...0xFF: return v
        case 0x100...: return 0x0100_0000 | v
        default: return nil
        }
    }

    public static func keysym(for key: KeyInput) -> UInt32? {
        if let s = special[key.usage] { return s }
        if let chars = key.characters, let scalar = chars.unicodeScalars.first, let sym = keysym(for: scalar) {
            return sym
        }
        if let pair = usLayout[key.usage] {
            return key.modifiers.contains(.shift) ? pair.1 : pair.0
        }
        return nil
    }
}

/// Stateful translation of `RemoteInput` into RFB messages (button mask, scroll accumulation,
/// pressed-key bookkeeping so every key-down gets a matching key-up).
struct VNCInputState {
    var buttonMask: UInt8 = 0
    var x: UInt16 = 0
    var y: UInt16 = 0
    var pressed: [UInt16: UInt32] = [:]
    var scrollAccumulator = (dx: 0.0, dy: 0.0)

    /// Points of trackpad travel per wheel "click".
    static let pointsPerScrollStep = 12.0

    static func bit(_ button: MouseButton) -> UInt8 {
        switch button {
        case .left: 1 << 0
        case .middle: 1 << 1
        case .right: 1 << 2
        case .back: 1 << 7
        case .forward: 0
        }
    }

    mutating func position(_ nx: Double, _ ny: Double, width: Int, height: Int) {
        let cx = min(max(nx, 0), 1), cy = min(max(ny, 0), 1)
        x = UInt16(clamping: Int((cx * Double(max(width - 1, 0))).rounded()))
        y = UInt16(clamping: Int((cy * Double(max(height - 1, 0))).rounded()))
    }

    mutating func messages(for input: RemoteInput, width: Int, height: Int) -> [[UInt8]] {
        switch input {
        case let .pointerMove(nx, ny):
            position(nx, ny, width: width, height: height)
            return [VNCProtocol.pointerEvent(buttonMask: buttonMask, x: x, y: y)]

        case let .pointerButton(button, isDown, nx, ny):
            position(nx, ny, width: width, height: height)
            if isDown { buttonMask |= Self.bit(button) } else { buttonMask &= ~Self.bit(button) }
            return [VNCProtocol.pointerEvent(buttonMask: buttonMask, x: x, y: y)]

        case let .scroll(dx, dy, isPrecise):
            let scale = isPrecise ? 1 / Self.pointsPerScrollStep : 1
            scrollAccumulator.dx += dx * scale
            scrollAccumulator.dy += dy * scale
            var out: [[UInt8]] = []
            // Wheel buttons: 4 = up, 5 = down, 6 = left, 7 = right (bits 3…6).
            func clicks(_ value: inout Double, positive: UInt8, negative: UInt8) {
                while abs(value) >= 1 {
                    let bit = value > 0 ? positive : negative
                    out.append(VNCProtocol.pointerEvent(buttonMask: buttonMask | bit, x: x, y: y))
                    out.append(VNCProtocol.pointerEvent(buttonMask: buttonMask, x: x, y: y))
                    value -= value > 0 ? 1 : -1
                    if out.count > 200 { value = 0 } // guard against absurd deltas
                }
            }
            clicks(&scrollAccumulator.dy, positive: 1 << 3, negative: 1 << 4)
            clicks(&scrollAccumulator.dx, positive: 1 << 5, negative: 1 << 6)
            return out

        case let .key(key):
            if key.isDown {
                guard let sym = VNCKeysym.keysym(for: key) else { return [] }
                pressed[key.usage] = sym
                return [VNCProtocol.keyEvent(keysym: sym, down: true)]
            }
            guard let sym = pressed.removeValue(forKey: key.usage) ?? VNCKeysym.keysym(for: key) else { return [] }
            return [VNCProtocol.keyEvent(keysym: sym, down: false)]

        case let .text(text):
            return text.unicodeScalars.compactMap(VNCKeysym.keysym(for:)).flatMap {
                [VNCProtocol.keyEvent(keysym: $0, down: true), VNCProtocol.keyEvent(keysym: $0, down: false)]
            }

        case .releaseAll:
            var out = pressed.values.map { VNCProtocol.keyEvent(keysym: $0, down: false) }
            pressed.removeAll()
            if buttonMask != 0 {
                buttonMask = 0
                out.append(VNCProtocol.pointerEvent(buttonMask: 0, x: x, y: y))
            }
            return out
        }
    }
}

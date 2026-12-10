import RDInput
import CoreGraphics
import Foundation
import os
import RDCore
import RDProtocol

/// Applies client input on the host.
public protocol InputInjector: AnyObject, Sendable {
    /// The display that normalized pointer coordinates refer to.
    func setTargetDisplay(_ display: DisplayInfo)
    func inject(_ event: InputEvent)
    /// Releases all keys/buttons this injector pressed (disconnect, focus loss).
    func releaseAll()
}

/// Records events instead of injecting them (tests).
public final class RecordingInjector: InputInjector, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (events: [InputEvent](), display: DisplayInfo?.none))

    public init() {}

    public var events: [InputEvent] { state.withLock { $0.events } }
    public var display: DisplayInfo? { state.withLock { $0.display } }

    public func setTargetDisplay(_ display: DisplayInfo) { state.withLock { $0.display = display } }
    public func inject(_ event: InputEvent) { state.withLock { $0.events.append(event) } }
    public func releaseAll() { state.withLock { $0.events.append(.releaseAll) } }
}

#if os(macOS)
import ApplicationServices

/// Posts Quartz events. Requires the Accessibility permission.
public final class CGEventInjector: InputInjector, @unchecked Sendable {
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).input", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private let log = Log("input")

    // Mutated on `queue` only.
    private var bounds = CGDisplayBounds(CGMainDisplayID())
    private var location = CGPoint.zero
    private var buttonsDown = Set<MouseButton>()
    private var keysDown = Set<UInt16>()
    private var scrollRemainder = CGPoint.zero

    public init() {}

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    public func setTargetDisplay(_ display: DisplayInfo) {
        queue.async { [self] in
            bounds = CGDisplayBounds(display.id)
            if bounds.isEmpty { bounds = CGDisplayBounds(CGMainDisplayID()) }
        }
    }

    public func inject(_ event: InputEvent) {
        queue.async { [self] in apply(event) }
    }

    public func releaseAll() {
        queue.async { [self] in
            for key in keysDown { postKey(macKey: key, down: false, flags: []) }
            for button in buttonsDown { postButton(button, down: false, clickCount: 1) }
            keysDown.removeAll()
            buttonsDown.removeAll()
        }
    }

    private func point(_ x: Float, _ y: Float) -> CGPoint {
        CGPoint(
            x: bounds.minX + CGFloat(min(max(x, 0), 1)) * (bounds.width - 1),
            y: bounds.minY + CGFloat(min(max(y, 0), 1)) * (bounds.height - 1)
        )
    }

    private func apply(_ event: InputEvent) {
        switch event {
        case let .mouseMove(x, y):
            location = point(x, y)
            let (type, button): (CGEventType, CGMouseButton) =
                if buttonsDown.contains(.left) { (.leftMouseDragged, .left) }
                else if buttonsDown.contains(.right) { (.rightMouseDragged, .right) }
                else if let other = buttonsDown.first { (.otherMouseDragged, cgButton(other)) }
                else { (.mouseMoved, .left) }
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button)?
                .post(tap: .cghidEventTap)

        case let .mouseButton(button, isDown, x, y, clickCount):
            location = point(x, y)
            if isDown { buttonsDown.insert(button) } else { buttonsDown.remove(button) }
            postButton(button, down: isDown, clickCount: Int64(max(clickCount, 1)))

        case let .scroll(dx, dy, isPrecise, phase):
            // Accumulate fractional pixels so slow trackpad scrolls are not lost to rounding.
            let total = CGPoint(x: scrollRemainder.x + CGFloat(dx), y: scrollRemainder.y + CGFloat(dy))
            let ix = Int32(total.x.rounded(.towardZero))
            let iy = Int32(total.y.rounded(.towardZero))
            scrollRemainder = CGPoint(x: total.x - CGFloat(ix), y: total.y - CGFloat(iy))
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: isPrecise ? .pixel : .line, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) else { return }
            if isPrecise {
                e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                switch phase {
                case .began: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
                case .changed: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
                case .ended: e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)
                case .momentum: e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
                case .none: break
                }
            }
            e.location = location
            e.post(tap: .cghidEventTap)

        case let .key(usage, isDown, modifiers):
            guard let macKey = MacKeyMap.macKeyCode(forHIDUsage: usage) else {
                log.debug("No macOS mapping for HID usage 0x\(String(usage, radix: 16))")
                return
            }
            if isDown { keysDown.insert(macKey) } else { keysDown.remove(macKey) }
            postKey(macKey: macKey, down: isDown, flags: Self.flags(modifiers))

        case let .text(text):
            postText(text)

        case .releaseAll:
            for key in keysDown { postKey(macKey: key, down: false, flags: []) }
            for button in buttonsDown { postButton(button, down: false, clickCount: 1) }
            keysDown.removeAll()
            buttonsDown.removeAll()
        }
    }

    private func cgButton(_ b: MouseButton) -> CGMouseButton {
        switch b {
        case .left: .left
        case .right: .right
        case .middle: .center
        case .back: CGMouseButton(rawValue: 3) ?? .center
        case .forward: CGMouseButton(rawValue: 4) ?? .center
        }
    }

    private func postButton(_ button: MouseButton, down: Bool, clickCount: Int64) {
        let type: CGEventType = switch button {
        case .left: down ? .leftMouseDown : .leftMouseUp
        case .right: down ? .rightMouseDown : .rightMouseUp
        default: down ? .otherMouseDown : .otherMouseUp
        }
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: cgButton(button)) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clickCount)
        e.post(tap: .cghidEventTap)
    }

    private func postKey(macKey: UInt16, down: Bool, flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: macKey, keyDown: down) else { return }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }

    private func postText(_ text: String) {
        // Newline and tab must be posted as the Return/Tab keys: apps ignore them as Unicode text.
        var run = ""
        for ch in text {
            let usage: UInt16? = switch ch {
            case "\n", "\r", "\r\n": HIDUsage.returnKey
            case "\t": HIDUsage.tab
            default: nil
            }
            if let usage, let macKey = MacKeyMap.macKeyCode(forHIDUsage: usage) {
                if !run.isEmpty { postUnicode(run); run = "" }
                postKey(macKey: macKey, down: true, flags: [])
                postKey(macKey: macKey, down: false, flags: [])
            } else {
                run.append(ch)
            }
        }
        if !run.isEmpty { postUnicode(run) }
    }

    private func postUnicode(_ text: String) {
        let utf16 = Array(text.utf16)
        var index = 0
        while index < utf16.count {
            let chunk = Array(utf16[index..<min(index + 20, utf16.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { buf in
                    e.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                e.post(tap: .cghidEventTap)
            }
            index += 20
        }
    }

    static func flags(_ m: ModifierFlags) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.command) { f.insert(.maskCommand) }
        if m.contains(.function) { f.insert(.maskSecondaryFn) }
        if m.contains(.capsLock) { f.insert(.maskAlphaShift) }
        return f
    }
}
#endif

#if os(macOS)
import AppKit
import RDInput
import RDRendering
import SwiftUI

/// Metal view that forwards mouse, trackpad and keyboard input to the remote session.
public final class RemoteDesktopNSView: MetalView {
    private weak var session: SessionController?
    var shortcutPolicy = KeyboardShortcutPolicy()
    private var keyMonitor: Any?
    private var trackingArea: NSTrackingArea?
    private var observers: [any NSObjectProtocol] = []

    init(renderer: MetalRenderer, session: SessionController) {
        self.session = session
        super.init(renderer: renderer)
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override public var acceptsFirstResponder: Bool { true }
    override public func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    /// Hides the local pointer over the remote image while the remote pointer is drawn instead.
    static let invisibleCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    override public func resetCursorRects() {
        super.resetCursorRects()
        if session?.showsCursorOverlay == true {
            addCursorRect(bounds, cursor: Self.invisibleCursor)
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        window.makeFirstResponder(self)
        // Never leave keys or buttons stuck down on the remote when focus leaves.
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session?.send(.releaseAll) }
        })
    }

    override public func becomeFirstResponder() -> Bool {
        installKeyMonitor()
        return true
    }

    override public func resignFirstResponder() -> Bool {
        removeKeyMonitor()
        session?.send(.releaseAll)
        return true
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Pointer

    private func normalized(_ event: NSEvent) -> CGPoint? {
        let local = convert(event.locationInWindow, from: nil)
        let topLeft = CGPoint(x: local.x, y: bounds.height - local.y)
        guard let layout = renderer.layout(drawableSize: drawableSize) else { return nil }
        return layout.normalizedPoint(fromDrawable: drawablePoint(fromViewPoint: topLeft))
    }

    private func move(_ event: NSEvent) {
        guard let p = normalized(event) else { return }
        session?.send(.pointerMove(x: p.x, y: p.y))
    }

    private func button(_ button: MouseButton, down: Bool, _ event: NSEvent) {
        guard let p = normalized(event) else { return }
        session?.send(.pointerButton(button, isDown: down, x: p.x, y: p.y))
    }

    override public func mouseMoved(with event: NSEvent) { move(event) }
    override public func mouseDragged(with event: NSEvent) { move(event) }
    override public func rightMouseDragged(with event: NSEvent) { move(event) }
    override public func otherMouseDragged(with event: NSEvent) { move(event) }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        button(.left, down: true, event)
    }

    override public func mouseUp(with event: NSEvent) { button(.left, down: false, event) }
    override public func rightMouseDown(with event: NSEvent) { button(.right, down: true, event) }
    override public func rightMouseUp(with event: NSEvent) { button(.right, down: false, event) }

    override public func otherMouseDown(with event: NSEvent) {
        button(MacInputMapper.mouseButton(forButtonNumber: event.buttonNumber), down: true, event)
    }

    override public func otherMouseUp(with event: NSEvent) {
        button(MacInputMapper.mouseButton(forButtonNumber: event.buttonNumber), down: false, event)
    }

    override public func scrollWheel(with event: NSEvent) {
        if let p = normalized(event) { session?.send(.pointerMove(x: p.x, y: p.y)) }
        session?.send(.scroll(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, isPrecise: event.hasPreciseScrollingDeltas))
    }

    // MARK: Keyboard

    /// A local monitor sees every key event, including ⌘-combinations whose key-up AppKit
    /// normally swallows, so modifiers are never left stuck on the remote.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, event.window === self.window, self.window?.firstResponder === self else { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the event was sent to the remote (and must not reach the local app).
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let usage = MacKeyMap.hidUsage(forMacKeyCode: event.keyCode) else { return false }
        let modifiers = MacInputMapper.modifiers(event.modifierFlags)
        switch event.type {
        case .flagsChanged:
            let down = MacInputMapper.isModifierPressed(keyCode: event.keyCode, flags: event.modifierFlags)
            session?.send(.key(KeyInput(usage: usage, characters: nil, isDown: down, modifiers: modifiers)))
            return false // let AppKit track modifier state too
        case .keyDown, .keyUp:
            if shortcutPolicy.handlesLocally(usage: usage, modifiers: modifiers) { return false }
            session?.send(.key(KeyInput(
                usage: usage,
                characters: event.charactersIgnoringModifiers,
                isDown: event.type == .keyDown,
                modifiers: modifiers
            )))
            return true
        default:
            return false
        }
    }
}

/// SwiftUI wrapper.
public struct RemoteDesktopView: NSViewRepresentable {
    @ObservedObject var session: SessionController
    let renderer: MetalRenderer
    var forwardAppShortcuts: Bool

    public init(session: SessionController, renderer: MetalRenderer, forwardAppShortcuts: Bool) {
        self.session = session
        self.renderer = renderer
        self.forwardAppShortcuts = forwardAppShortcuts
    }

    public func makeNSView(context _: Context) -> RemoteDesktopNSView {
        RemoteDesktopNSView(renderer: renderer, session: session)
    }

    public func updateNSView(_ view: RemoteDesktopNSView, context _: Context) {
        view.shortcutPolicy = KeyboardShortcutPolicy(forwardAppShortcuts: forwardAppShortcuts)
        view.requestRedraw()
        view.window?.invalidateCursorRects(for: view)
    }
}
#endif

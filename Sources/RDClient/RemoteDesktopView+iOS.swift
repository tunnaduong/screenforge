#if os(iOS)
import RDInput
import RDRendering
import SwiftUI
import UIKit

/// Metal view with touch, trackpad and keyboard input for iPhone and iPad.
///
/// Touch mode: tap = click where you tap, drag = mouse drag, long press / two-finger tap = right click.
/// Trackpad mode: the screen moves a cursor; tap = click at the cursor.
/// Both: two-finger drag scrolls (or pans when zoomed in), pinch zooms.
public final class RemoteDesktopUIView: MetalView, UIKeyInput, UIGestureRecognizerDelegate {
    private weak var session: SessionController?
    var mode: TouchInputMode = .touch
    /// Normalized cursor position used in trackpad mode.
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var pinchStartZoom: CGFloat = 1
    private var lastPan = CGPoint.zero
    private var softwareKeyboardVisible = false

    // UITextInputTraits: send keystrokes exactly as typed.
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var keyboardType: UIKeyboardType = .asciiCapable

    init(renderer: MetalRenderer, session: SessionController) {
        self.session = session
        super.init(renderer: renderer)
        isMultipleTouchEnabled = true
        installGestures()
    }

    override public var canBecomeFirstResponder: Bool { true }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    private let hiddenKeyboard = UIView(frame: .zero)

    /// nil shows the system keyboard; an empty view hides it while keeping first-responder status.
    override public var inputView: UIView? { softwareKeyboardVisible ? nil : hiddenKeyboard }

    func setSoftwareKeyboard(visible: Bool) {
        guard visible != softwareKeyboardVisible else { return }
        softwareKeyboardVisible = visible
        reloadInputViews()
        if !isFirstResponder { becomeFirstResponder() }
    }

    // MARK: Geometry

    private func normalized(_ viewPoint: CGPoint) -> CGPoint? {
        let scale = contentScaleFactor
        guard let layout = renderer.layout(drawableSize: drawableSize) else { return nil }
        return layout.normalizedPoint(fromDrawable: CGPoint(x: viewPoint.x * scale, y: viewPoint.y * scale))
    }

    /// Size of the remote image on screen, in points.
    private var contentSizeInPoints: CGSize {
        guard let layout = renderer.layout(drawableSize: drawableSize) else { return bounds.size }
        let r = layout.contentRect
        return CGSize(width: r.width / contentScaleFactor, height: r.height / contentScaleFactor)
    }

    private func target(for recognizer: UIGestureRecognizer) -> CGPoint? {
        mode == .trackpad ? cursor : normalized(recognizer.location(in: self))
    }

    private func click(_ button: MouseButton, at p: CGPoint) {
        session?.send(.pointerMove(x: p.x, y: p.y))
        session?.send(.pointerButton(button, isDown: true, x: p.x, y: p.y))
        session?.send(.pointerButton(button, isDown: false, x: p.x, y: p.y))
    }

    // MARK: Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.5
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.allowedScrollTypesMask = .all // iPad trackpad / mouse wheel
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

        tap.require(toFail: longPress)
        for g in [tap, twoFingerTap, longPress, pan, twoFingerPan, pinch, hover] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    public func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        // Pinch-zoom and two-finger pan work together.
        (a is UIPinchGestureRecognizer && b is UIPanGestureRecognizer) || (b is UIPinchGestureRecognizer && a is UIPanGestureRecognizer)
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard let p = target(for: g) else { return }
        click(.left, at: p)
    }

    @objc private func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
        guard let p = mode == .trackpad ? cursor : normalized(g.location(in: self)) else { return }
        click(.right, at: p)
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let p = target(for: g) else { return }
        click(.right, at: p)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch mode {
        case .touch:
            guard let p = normalized(g.location(in: self)) else { return }
            switch g.state {
            case .began:
                session?.send(.pointerMove(x: p.x, y: p.y))
                session?.send(.pointerButton(.left, isDown: true, x: p.x, y: p.y))
            case .changed:
                session?.send(.pointerMove(x: p.x, y: p.y))
            default:
                session?.send(.pointerButton(.left, isDown: false, x: p.x, y: p.y))
            }
        case .trackpad:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            let size = contentSizeInPoints
            guard size.width > 0, size.height > 0 else { return }
            // Slight acceleration feels closer to a real trackpad.
            let speed = 1.2 + min(hypot(t.x, t.y) / 20, 1.5)
            cursor.x = min(max(cursor.x + t.x * speed / size.width, 0), 1)
            cursor.y = min(max(cursor.y + t.y * speed / size.height, 0), 1)
            session?.send(.pointerMove(x: cursor.x, y: cursor.y))
        }
    }

    @objc private func handleTwoFingerPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if renderer.zoom > 1.01 {
            let s = contentScaleFactor
            renderer.pan = CGPoint(x: renderer.pan.x + t.x * s, y: renderer.pan.y + t.y * s)
            requestRedraw()
        } else {
            if mode == .touch, g.state == .began, let p = normalized(g.location(in: self)) {
                session?.send(.pointerMove(x: p.x, y: p.y))
            }
            session?.send(.scroll(dx: t.x, dy: t.y, isPrecise: true))
        }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStartZoom = renderer.zoom
        case .changed:
            renderer.zoom = pinchStartZoom * g.scale
            requestRedraw()
        default:
            if renderer.zoom < 1.05 {
                renderer.zoom = 1
                renderer.pan = .zero
                requestRedraw()
            }
        }
    }

    @objc private func handleHover(_ g: UIHoverGestureRecognizer) {
        guard let p = normalized(g.location(in: self)) else { return }
        cursor = p
        session?.send(.pointerMove(x: p.x, y: p.y))
    }

    // MARK: Keyboard (UIKeyInput = software keyboard)

    public var hasText: Bool { true }

    public func insertText(_ text: String) {
        session?.sendText(text)
    }

    public func deleteBackward() {
        session?.tapKey(usage: HIDUsage.deleteBackward)
    }

    // MARK: Hardware keyboard

    override public func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override public func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override public func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    private func forward(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            handled = true
            session?.send(.key(KeyInput(
                usage: UInt16(truncatingIfNeeded: key.keyCode.rawValue),
                characters: key.charactersIgnoringModifiers.isEmpty ? nil : key.charactersIgnoringModifiers,
                isDown: down,
                modifiers: Self.modifiers(key.modifierFlags)
            )))
        }
        return handled
    }

    static func modifiers(_ flags: UIKeyModifierFlags) -> ModifierFlags {
        var m: ModifierFlags = []
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.control) { m.insert(.control) }
        if flags.contains(.alternate) { m.insert(.option) }
        if flags.contains(.command) { m.insert(.command) }
        if flags.contains(.alphaShift) { m.insert(.capsLock) }
        return m
    }
}

/// SwiftUI wrapper.
public struct RemoteDesktopView: UIViewRepresentable {
    @ObservedObject var session: SessionController
    let renderer: MetalRenderer
    var mode: TouchInputMode
    var showsKeyboard: Bool

    public init(session: SessionController, renderer: MetalRenderer, mode: TouchInputMode, showsKeyboard: Bool) {
        self.session = session
        self.renderer = renderer
        self.mode = mode
        self.showsKeyboard = showsKeyboard
    }

    public func makeUIView(context _: Context) -> RemoteDesktopUIView {
        RemoteDesktopUIView(renderer: renderer, session: session)
    }

    public func updateUIView(_ view: RemoteDesktopUIView, context _: Context) {
        view.mode = mode
        view.setSoftwareKeyboard(visible: showsKeyboard)
        view.requestRedraw()
    }
}
#endif

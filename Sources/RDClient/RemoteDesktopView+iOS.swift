#if os(iOS)
import RDInput
import RDRendering
import SwiftUI
import UIKit

/// Metal view with touch, trackpad and keyboard input for iPhone and iPad.
///
/// Touch mode: tap = click where you tap, drag = mouse drag, long press / two-finger tap = right click.
/// Trackpad mode: the screen moves a cursor; tap = click at the cursor.
/// Both: two-finger swipe scrolls in any direction (with momentum), pinch zooms around the fingers,
/// three-finger drag pans a zoomed-in view.
public final class RemoteDesktopUIView: MetalView, UIKeyInput, UIGestureRecognizerDelegate {
    private weak var session: SessionController?
    var mode: TouchInputMode = .touch
    /// Normalized cursor position used in trackpad mode.
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var pinchStartZoom: CGFloat = 1
    private var softwareKeyboardVisible = false

    /// A two-finger gesture is either a scroll or a zoom, decided by whichever moves first,
    /// so scrolling never accidentally zooms (and vice versa).
    private enum TwoFingerIntent { case undecided, scroll, zoom }
    private var twoFingerIntent = TwoFingerIntent.undecided
    private var scrollTravel = CGPoint.zero
    private var scrollAxes: (x: Bool, y: Bool) = (true, true)
    private var scrollAxesDecided = false

    private var momentumLink: CADisplayLink?
    private var momentumVelocity = CGPoint.zero
    private var momentumLastTimestamp: CFTimeInterval = 0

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
        let threeFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleThreeFingerPan(_:)))
        threeFingerPan.minimumNumberOfTouches = 3
        threeFingerPan.maximumNumberOfTouches = 3
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

        tap.require(toFail: longPress)
        for g in [tap, twoFingerTap, longPress, pan, twoFingerPan, threeFingerPan, pinch, hover] as [UIGestureRecognizer] {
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
            keepCursorVisible()
        }
    }

    override public func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        stopMomentum() // touching the screen stops a fling, like UIScrollView
        super.touchesBegan(touches, with: event)
    }

    @objc private func handleTwoFingerPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            stopMomentum()
            scrollTravel = .zero
            scrollAxes = (true, true)
            scrollAxesDecided = false
            if mode == .touch, let p = normalized(g.location(in: self)) {
                // Scroll whatever is under the fingers.
                session?.send(.pointerMove(x: p.x, y: p.y))
            }
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            guard twoFingerIntent != .zoom else { return }
            scrollTravel.x += t.x
            scrollTravel.y += t.y
            let distance = hypot(scrollTravel.x, scrollTravel.y)
            if twoFingerIntent == .undecided, distance > 8 { twoFingerIntent = .scroll }
            guard twoFingerIntent == .scroll else { return }
            if !scrollAxesDecided, distance > 12 {
                // Lock to one axis when the swipe is clearly vertical or horizontal.
                let ax = abs(scrollTravel.x), ay = abs(scrollTravel.y)
                if ay > ax * 2 { scrollAxes = (false, true) } else if ax > ay * 2 { scrollAxes = (true, false) }
                scrollAxesDecided = true
            }
            sendScroll(t)
        case .ended:
            if twoFingerIntent == .scroll {
                let v = g.velocity(in: self)
                startMomentum(CGPoint(x: scrollAxes.x ? v.x : 0, y: scrollAxes.y ? v.y : 0))
            }
            twoFingerIntent = .undecided
        default:
            twoFingerIntent = .undecided
        }
    }

    /// Fraction of finger travel applied to the remote page per swipe.
    static let scrollSpeed: CGFloat = 0.6

    private func sendScroll(_ delta: CGPoint) {
        let dx = scrollAxes.x ? delta.x : 0
        let dy = scrollAxes.y ? delta.y : 0
        guard dx != 0 || dy != 0 else { return }
        // Negated: the content follows the fingers (the protocol's positive dy scrolls the view up).
        // Scaled down from the raw finger travel so a swipe moves the page at a comfortable pace.
        session?.send(.scroll(dx: -dx * Self.scrollSpeed, dy: -dy * Self.scrollSpeed, isPrecise: true))
    }

    // MARK: Momentum

    private func startMomentum(_ velocity: CGPoint) {
        guard hypot(velocity.x, velocity.y) > 200 else { return }
        momentumVelocity = velocity
        momentumLastTimestamp = 0
        let link = CADisplayLink(target: self, selector: #selector(stepMomentum(_:)))
        link.add(to: .main, forMode: .common)
        momentumLink = link
    }

    private func stopMomentum() {
        momentumLink?.invalidate()
        momentumLink = nil
    }

    @objc private func stepMomentum(_ link: CADisplayLink) {
        if momentumLastTimestamp == 0 {
            momentumLastTimestamp = link.timestamp
            return
        }
        let dt = link.timestamp - momentumLastTimestamp
        momentumLastTimestamp = link.timestamp
        sendScroll(CGPoint(x: momentumVelocity.x * dt, y: momentumVelocity.y * dt))
        // Same feel as UIScrollView's normal deceleration rate (≈0.998 per ms).
        let decay = pow(0.998, dt * 1000)
        momentumVelocity.x *= decay
        momentumVelocity.y *= decay
        if hypot(momentumVelocity.x, momentumVelocity.y) < 30 { stopMomentum() }
    }

    // MARK: Zoom & pan

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStartZoom = renderer.zoom
        case .changed:
            guard twoFingerIntent != .scroll else { return }
            if twoFingerIntent == .undecided, abs(g.scale - 1) > 0.08 { twoFingerIntent = .zoom }
            guard twoFingerIntent == .zoom else { return }
            setZoom(pinchStartZoom * g.scale, focus: g.location(in: self))
        default:
            if renderer.zoom < 1.05 {
                renderer.zoom = 1
                renderer.pan = .zero
                requestRedraw()
            }
            if twoFingerIntent == .zoom { twoFingerIntent = .undecided }
        }
    }

    /// Zooms keeping the remote point under `focus` (view coordinates) fixed on screen.
    private func setZoom(_ zoom: CGFloat, focus: CGPoint) {
        let scale = contentScaleFactor
        let f = CGPoint(x: focus.x * scale, y: focus.y * scale)
        guard let before = renderer.layout(drawableSize: drawableSize) else { return }
        let r0 = before.contentRect
        let n = CGPoint(x: (f.x - r0.minX) / max(r0.width, 1), y: (f.y - r0.minY) / max(r0.height, 1))
        renderer.zoom = zoom
        guard let after = renderer.layout(drawableSize: drawableSize) else { return }
        let w = after.contentRect.width, h = after.contentRect.height
        let pan = CGPoint(x: f.x - n.x * w - (drawableSize.width - w) / 2, y: f.y - n.y * h - (drawableSize.height - h) / 2)
        setPan(pan)
    }

    private func setPan(_ pan: CGPoint) {
        renderer.pan = pan
        // Store the clamped value so further drags don't have to "unwind" an overshoot.
        renderer.pan = renderer.layout(drawableSize: drawableSize)?.pan ?? .zero
        requestRedraw()
    }

    @objc private func handleThreeFingerPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        let s = contentScaleFactor
        setPan(CGPoint(x: renderer.pan.x + t.x * s, y: renderer.pan.y + t.y * s))
    }

    /// Trackpad mode: when zoomed in, scroll the view so the cursor stays visible.
    private func keepCursorVisible() {
        guard renderer.zoom > 1.01, let layout = renderer.layout(drawableSize: drawableSize) else { return }
        let p = layout.drawablePoint(fromNormalized: cursor)
        let margin = min(drawableSize.width, drawableSize.height) * 0.12
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < margin { dx = margin - p.x } else if p.x > drawableSize.width - margin { dx = drawableSize.width - margin - p.x }
        if p.y < margin { dy = margin - p.y } else if p.y > drawableSize.height - margin { dy = drawableSize.height - margin - p.y }
        if dx != 0 || dy != 0 { setPan(CGPoint(x: renderer.pan.x + dx, y: renderer.pan.y + dy)) }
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

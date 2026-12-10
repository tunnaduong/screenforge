#if os(iOS)
import QuartzCore
import RDInput
import RDRendering
import SwiftUI
import UIKit

/// Hidden text view that owns the software keyboard.
///
/// A real `UITextView` (instead of `UIKeyInput`) lets iOS run its own text composition, so
/// Vietnamese Telex and other input methods work, and the system repeats Delete while it is held.
/// Committed text is forwarded to the remote as key presses; the sentinel character keeps a
/// character in the field so that Delete always has something to remove.
final class RemoteTextInputView: UITextView, UITextViewDelegate {
    private static let sentinel = "\u{200B}"

    /// Hardware key presses; returns true when the press was forwarded to the remote.
    var onHardwareKeys: ((Set<UIPress>, Bool) -> Bool)?
    /// Text the user committed (typed characters, Return as "\n", Tab as "\t").
    var onText: ((String) -> Void)?
    /// One Delete press.
    var onDelete: (() -> Void)?

    private let hiddenInput = UIView(frame: .zero)

    /// True shows the system keyboard; false uses an empty input view so hardware keys still reach us.
    var showsSystemKeyboard = false {
        didSet {
            guard oldValue != showsSystemKeyboard else { return }
            inputView = showsSystemKeyboard ? nil : hiddenInput
            reloadInputViews()
        }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        delegate = self
        resetToSentinel()
        // Send keystrokes exactly as typed. The default keyboard (not ASCII-only) is what offers
        // the Vietnamese keyboard.
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardType = .default
        backgroundColor = .clear
        alpha = 0.01
        inputView = hiddenInput
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if onHardwareKeys?(presses, true) == true { return }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if onHardwareKeys?(presses, false) == true { return }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if onHardwareKeys?(presses, false) == true { return }
        super.pressesCancelled(presses, with: event)
    }

    private func resetToSentinel() {
        text = Self.sentinel
        selectedRange = NSRange(location: 1, length: 0)
    }

    // MARK: UITextViewDelegate

    func textViewDidChange(_ textView: UITextView) {
        // Still composing (marked text): wait until the input method commits it.
        guard markedTextRange == nil else { return }
        let current = text ?? ""
        // Changes made here do not call back into the delegate.
        resetToSentinel()
        if !current.hasPrefix(Self.sentinel) { onDelete?() } // the sentinel itself was deleted
        let typed = current.hasPrefix(Self.sentinel) ? String(current.dropFirst()) : current
        if !typed.isEmpty { onText?(typed) }
    }
}

/// Metal view with touch, trackpad and keyboard input for iPhone and iPad.
///
/// Touch mode: tap = click where you tap, drag = mouse drag, long press / two-finger tap = right click.
/// Trackpad mode: the screen moves a cursor; tap = click at the cursor; double-tap then drag = drag.
/// Both: two-finger swipe scrolls in any direction (with momentum), pinch zooms around the fingers,
/// three-finger drag pans a zoomed-in view.
public final class RemoteDesktopUIView: MetalView, UIGestureRecognizerDelegate {
    private weak var session: SessionController?
    var mode: TouchInputMode = .touch
    /// Normalized cursor position used in trackpad mode.
    private var cursor = CGPoint(x: 0.5, y: 0.5)
    private var pinchStartZoom: CGFloat = 1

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

    /// When the last single touch ended; a touch that starts soon after arms a double-tap drag.
    private var lastTouchEnded: CFTimeInterval = -1
    private var doubleTapArmed = false
    /// The left button is held down by a double-tap drag (trackpad mode).
    private var dragging = false

    private let textInput = RemoteTextInputView()

    init(renderer: MetalRenderer, session: SessionController) {
        self.session = session
        super.init(renderer: renderer)
        isMultipleTouchEnabled = true
        addSubview(textInput)
        textInput.onHardwareKeys = { [weak self] presses, down in self?.forward(presses, down: down) ?? false }
        textInput.onText = { [weak self] text in self?.session?.sendText(text) }
        textInput.onDelete = { [weak self] in self?.session?.tapKey(usage: HIDUsage.deleteBackward) }
        installGestures()
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { textInput.becomeFirstResponder() }
    }

    func setSoftwareKeyboard(visible: Bool) {
        guard visible != textInput.showsSystemKeyboard else { return }
        textInput.showsSystemKeyboard = visible
        if !textInput.isFirstResponder { textInput.becomeFirstResponder() }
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
        lastTouchEnded = CACurrentMediaTime()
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
                cursor = p
                session?.send(.pointerMove(x: p.x, y: p.y))
                keepCursorVisible()
                session?.send(.pointerButton(.left, isDown: true, x: p.x, y: p.y))
            case .changed:
                // Dragging to the edge while zoomed pans the view, so the rest of the desktop can be reached.
                cursor = p
                session?.send(.pointerMove(x: p.x, y: p.y))
                keepCursorVisible()
            default:
                session?.send(.pointerButton(.left, isDown: false, x: p.x, y: p.y))
            }
        case .trackpad:
            if g.state == .began, doubleTapArmed {
                // Double tap, then drag: hold the left button at the cursor for the whole drag.
                doubleTapArmed = false
                dragging = true
                session?.send(.pointerButton(.left, isDown: true, x: cursor.x, y: cursor.y))
            }
            if g.state == .ended || g.state == .cancelled || g.state == .failed {
                if dragging {
                    dragging = false
                    session?.send(.pointerButton(.left, isDown: false, x: cursor.x, y: cursor.y))
                }
                g.setTranslation(.zero, in: self)
                return
            }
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
        // A single touch soon after another single touch is the second tap of a double tap.
        doubleTapArmed = touches.count == 1 && CACurrentMediaTime() - lastTouchEnded < 0.35
        super.touchesBegan(touches, with: event)
    }

    override public func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.count == 1 { lastTouchEnded = CACurrentMediaTime() }
        super.touchesEnded(touches, with: event)
    }

    // A recognized tap or pan makes UIKit cancel the touch for this view instead of ending it,
    // so the end time must be recorded here too.
    override public func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if touches.count == 1 { lastTouchEnded = CACurrentMediaTime() }
        super.touchesCancelled(touches, with: event)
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
            if renderer.zoom > 1.01 {
                // Zoomed in: two fingers move the view around the remote desktop instead of scrolling it.
                let s = contentScaleFactor
                setPan(CGPoint(x: renderer.pan.x + t.x * s, y: renderer.pan.y + t.y * s))
                return
            }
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
    static let scrollSpeed: CGFloat = 0.4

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
        let visible = after.visibleRect
        let pan = CGPoint(x: f.x - n.x * w - (visible.midX - w / 2), y: f.y - n.y * h - (visible.midY - h / 2))
        setPan(pan)
    }

    /// Points at the top and bottom of this view covered by the app's bars and the keyboard.
    /// The view itself fills the screen; the remote image is fitted and clamped to the uncovered part,
    /// so its bottom edge can always be brought up just above the bars.
    public func setObscured(top: CGFloat, bottom: CGFloat) {
        let s = contentScaleFactor
        let new = (top: top * s, bottom: bottom * s)
        let old = renderer.obscuredInsets
        guard abs(new.top - old.top) > 0.5 || abs(new.bottom - old.bottom) > 0.5 else { return }
        renderer.obscuredInsets = new
        if renderer.zoom > 1.01 {
            // Keep what sat at the bottom of the visible area there: the keyboard pushes the desktop up.
            // The visible centre moves by (Δtop − Δbottom) / 2; shifting the pan by −(Δtop + Δbottom) / 2
            // on top of that moves the content up by exactly Δbottom.
            let dTop = new.top - old.top, dBottom = new.bottom - old.bottom
            setPan(CGPoint(x: renderer.pan.x, y: renderer.pan.y - (dTop + dBottom) / 2))
        } else {
            setPan(renderer.pan)
        }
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
        let v = layout.visibleRect
        let margin = min(v.width, v.height) * 0.12
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < v.minX + margin { dx = v.minX + margin - p.x } else if p.x > v.maxX - margin { dx = v.maxX - margin - p.x }
        if p.y < v.minY + margin { dy = v.minY + margin - p.y } else if p.y > v.maxY - margin { dy = v.maxY - margin - p.y }
        if dx != 0 || dy != 0 { setPan(CGPoint(x: renderer.pan.x + dx, y: renderer.pan.y + dy)) }
    }

    @objc private func handleHover(_ g: UIHoverGestureRecognizer) {
        guard let p = normalized(g.location(in: self)) else { return }
        cursor = p
        session?.send(.pointerMove(x: p.x, y: p.y))
    }

    // MARK: Hardware keyboard

    /// Forwards hardware key presses to the remote. Returns true when at least one press was forwarded.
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
    /// Points covered at the top and bottom of the view by bars and the keyboard.
    var obscuredTop: CGFloat
    var obscuredBottom: CGFloat

    public init(
        session: SessionController,
        renderer: MetalRenderer,
        mode: TouchInputMode,
        showsKeyboard: Bool,
        obscuredTop: CGFloat = 0,
        obscuredBottom: CGFloat = 0
    ) {
        self.session = session
        self.renderer = renderer
        self.mode = mode
        self.showsKeyboard = showsKeyboard
        self.obscuredTop = obscuredTop
        self.obscuredBottom = obscuredBottom
    }

    public func makeUIView(context _: Context) -> RemoteDesktopUIView {
        RemoteDesktopUIView(renderer: renderer, session: session)
    }

    public func updateUIView(_ view: RemoteDesktopUIView, context _: Context) {
        view.mode = mode
        view.setSoftwareKeyboard(visible: showsKeyboard)
        view.setObscured(top: obscuredTop, bottom: obscuredBottom)
        view.requestRedraw()
    }
}
#endif

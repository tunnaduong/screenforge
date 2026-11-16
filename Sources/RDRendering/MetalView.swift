import Foundation
import MetalKit
import QuartzCore

/// `MTKView` configured for low-latency remote desktop presentation.
///
/// The view does not run a continuous render loop: it redraws only when a new frame arrives
/// (or on resize), and the redraw is coalesced with the display's vsync by the system.
/// Platform input handling lives in subclasses (see `RDClient.RemoteDesktopNSView`).
open class MetalView: MTKView {
    public let renderer: MetalRenderer

    public init(renderer: MetalRenderer) {
        self.renderer = renderer
        super.init(frame: CGRect(x: 0, y: 0, width: 640, height: 400), device: renderer.device)
        configure()
    }

    @available(*, unavailable)
    public required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported") // not used: views are created in code only
    }

    private func configure() {
        colorPixelFormat = RenderPipeline.colorPixelFormat
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        preferredFramesPerSecond = 120
        delegate = renderer
        clearColor = MTLClearColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1)
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.isOpaque = true
            metalLayer.maximumDrawableCount = 3
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            #if os(macOS)
            metalLayer.displaySyncEnabled = true
            #endif
        }
        renderer.frameBuffer.setOnNewFrame { [weak self] in
            DispatchQueue.main.async { self?.requestRedraw() }
        }
    }

    /// Schedules a redraw on the next display refresh.
    public func requestRedraw() {
        #if os(macOS)
        needsDisplay = true
        #else
        setNeedsDisplay()
        #endif
    }

    /// Size of the drawable in pixels for a point in view coordinates (top-left origin).
    public func drawablePoint(fromViewPoint p: CGPoint) -> CGPoint {
        let sx = bounds.width > 0 ? drawableSize.width / bounds.width : 1
        let sy = bounds.height > 0 ? drawableSize.height / bounds.height : 1
        return CGPoint(x: p.x * sx, y: p.y * sy)
    }
}

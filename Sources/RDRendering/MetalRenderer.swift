import CoreGraphics
import CoreVideo
import Foundation
import Metal
import MetalKit
import os

import RDConnection
import RDCore

public struct RenderStats: Sendable, Equatable {
    /// New remote frames presented per second.
    public var presentedFPS: Double = 0
    /// GPU execution time for the last frames (EWMA), milliseconds.
    public var gpuMs: Double?
    public var skippedFrames: UInt64 = 0
}

/// Draws decoded remote frames with Metal.
///
/// Hot-path properties:
/// - no per-frame allocations besides the command buffer (textures come from `TextureManager`),
/// - at most `maxFramesInFlight` command buffers queued (bounded latency and memory),
/// - newest-frame-wins via `FrameBuffer`, so slow displays never build a queue.
public final class MetalRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    public static let maxFramesInFlight = 3

    public let device: any MTLDevice
    public let frameBuffer = FrameBuffer()
    private let commandQueue: any MTLCommandQueue
    private let pipeline: RenderPipeline
    private let textureManager: TextureManager
    private let inflight = DispatchSemaphore(value: MetalRenderer.maxFramesInFlight)
    private let log = Log("renderer")

    private struct Presentation {
        var mode: ScalingMode = .fit
        var zoom: CGFloat = 1
        var pan: CGPoint = .zero
        var obscuredTop: CGFloat = 0
        var obscuredBottom: CGFloat = 0
        var clearColor = MTLClearColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1)
        var cursorTexture: (any MTLTexture)?
        var cursorSize = CGSize.zero
        var cursorHotspot = CGPoint.zero
        var cursorPosition: CGPoint? = CGPoint(x: 0.5, y: 0.5)
        /// Screen pixels per point; the pointer is drawn at its native on-screen size.
        var cursorScale: CGFloat = 2
    }

    private let presentation = OSAllocatedUnfairLock(initialState: Presentation())
    private let statsState = OSAllocatedUnfairLock(initialState: (gpu: EWMA(alpha: 0.1), presented: RateMeter(windowSeconds: 1)))

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device else { throw RenderError.noMetalDevice }
        guard let queue = device.makeCommandQueue() else { throw RenderError.commandBufferUnavailable }
        self.device = device
        commandQueue = queue
        commandQueue.label = "RemoteDesktop"
        pipeline = try RenderPipeline(device: device)
        textureManager = try TextureManager(device: device)
        super.init()
        setCursor(Self.defaultArrow())
    }

    // MARK: Presentation state (thread-safe)

    public var scalingMode: ScalingMode {
        get { presentation.withLock { $0.mode } }
        set { presentation.withLock { $0.mode = newValue; $0.pan = .zero } }
    }

    public var zoom: CGFloat {
        get { presentation.withLock { $0.zoom } }
        set { presentation.withLock { $0.zoom = max(1, min(newValue, 8)) } }
    }

    public var pan: CGPoint {
        get { presentation.withLock { $0.pan } }
        set { presentation.withLock { $0.pan = newValue } }
    }

    /// Drawable pixels covered at the top and bottom by controls or the keyboard (see `ViewportLayout`).
    public var obscuredInsets: (top: CGFloat, bottom: CGFloat) {
        get { presentation.withLock { ($0.obscuredTop, $0.obscuredBottom) } }
        set { presentation.withLock { $0.obscuredTop = newValue.top; $0.obscuredBottom = newValue.bottom } }
    }

    public func setClearColor(red: Double, green: Double, blue: Double) {
        presentation.withLock { $0.clearColor = MTLClearColor(red: red, green: green, blue: blue, alpha: 1) }
    }

    /// Layout of the current frame in a drawable of the given size (for input mapping).
    public func layout(drawableSize: CGSize) -> ViewportLayout? {
        guard let frame = frameBuffer.latest else { return nil }
        let p = presentation.withLock { $0 }
        var layout = ViewportLayout(
            contentSize: CGSize(width: frame.width, height: frame.height),
            drawableSize: drawableSize,
            mode: p.mode,
            zoom: p.zoom,
            pan: p.pan,
            obscuredTop: p.obscuredTop,
            obscuredBottom: p.obscuredBottom
        )
        layout.pan = layout.clamped(pan: p.pan)
        return layout
    }

    public var stats: RenderStats {
        let skipped = frameBuffer.skippedFrames
        return statsState.withLock { s in
            RenderStats(presentedFPS: s.presented.rate(), gpuMs: s.gpu.value, skippedFrames: skipped)
        }
    }

    /// Call when the stream resolution changes or on memory pressure.
    public func flushTextureCache() {
        textureManager.flush()
    }

    // MARK: Cursor overlay

    /// Called on the main thread when the overlay changes and the view should redraw.
    public var onNeedsRedraw: (() -> Void)?

    /// Screen pixels per point. The pointer keeps its native size on screen whatever the remote scale.
    public var cursorScale: CGFloat {
        get { presentation.withLock { $0.cursorScale } }
        set { presentation.withLock { $0.cursorScale = newValue } }
    }

    /// Whether a pointer image is currently drawn over the remote desktop.
    public var hasCursorOverlay: Bool { presentation.withLock { $0.cursorTexture != nil } }

    /// Replaces the pointer image. `nil` hides it.
    public func setCursor(_ cursor: RemoteCursor?) {
        let texture = cursor.flatMap { Self.makeTexture(device: device, width: $0.width, height: $0.height, bgra: $0.pixels) }
        presentation.withLock { p in
            p.cursorTexture = texture
            p.cursorSize = CGSize(width: cursor?.width ?? 0, height: cursor?.height ?? 0)
            p.cursorHotspot = CGPoint(x: cursor?.hotspotX ?? 0, y: cursor?.hotspotY ?? 0)
        }
        onNeedsRedraw?()
    }

    /// Moves the pointer. `position` is normalized (0…1) over the remote desktop.
    public func setCursorPosition(_ position: CGPoint) {
        presentation.withLock { $0.cursorPosition = position }
        onNeedsRedraw?()
    }

    private func drawCursor(encoder: any MTLRenderCommandEncoder, layout: ViewportLayout, presentation p: Presentation) {
        guard let texture = p.cursorTexture, let position = p.cursorPosition, layout.isValid else { return }
        let dw = layout.drawableSize.width, dh = layout.drawableSize.height
        guard dw > 0, dh > 0 else { return }
        let scale = p.cursorScale
        let origin = layout.drawablePoint(fromNormalized: position)
        let left = origin.x - p.cursorHotspot.x * scale
        let top = origin.y - p.cursorHotspot.y * scale
        let right = left + p.cursorSize.width * scale
        let bottom = top + p.cursorSize.height * scale
        var quad = SIMD4<Float>(
            Float(left / dw * 2 - 1), Float(1 - bottom / dh * 2),
            Float(right / dw * 2 - 1), Float(1 - top / dh * 2)
        )
        encoder.setRenderPipelineState(pipeline.cursorState)
        encoder.setVertexBytes(&quad, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(pipeline.linearSampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    static func makeTexture(device: any MTLDevice, width: Int, height: Int, bgra: Data) -> (any MTLTexture)? {
        guard width > 0, height > 0, bgra.count == width * height * 4 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bgra.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
            }
        }
        return texture
    }

    /// Fallback pointer used until the server sends its own shape. X = black outline, O = white, space = transparent.
    static let defaultArrowRows: [String] = [
        "X...........",
        "XX..........",
        "XOX.........",
        "XOOX........",
        "XOOOX.......",
        "XOOOOX......",
        "XOOOOOX.....",
        "XOOOOOOX....",
        "XOOOOOOOX...",
        "XOOOOOOOOX..",
        "XOOOOOXXXXX.",
        "XOOXOOX.....",
        "XOX XOOX....",
        "XX  XOOX....",
        "X    XOOX...",
        "     XOOX...",
        "      XX....",
    ]

    static func defaultArrow() -> RemoteCursor {
        let width = 12, height = defaultArrowRows.count
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        for (y, row) in defaultArrowRows.enumerated() {
            let chars = Array(row)
            for x in 0..<width {
                let c: Character = x < chars.count ? chars[x] : "."
                let o = (y * width + x) * 4
                switch c {
                case "X":
                    bgra[o + 3] = 255
                case "O":
                    bgra[o] = 255; bgra[o + 1] = 255; bgra[o + 2] = 255; bgra[o + 3] = 255
                default:
                    break
                }
            }
        }
        return RemoteCursor(width: width, height: height, hotspotX: 0, hotspotY: 0, pixels: Data(bgra))
    }

    // MARK: MTKViewDelegate

    public func mtkView(_: MTKView, drawableSizeWillChange _: CGSize) {}

    public func draw(in view: MTKView) {
        // Never block the main thread waiting for the GPU: skip this refresh if saturated.
        guard inflight.wait(timeout: .now()) == .success else {
            #if os(macOS)
            view.needsDisplay = true
            #endif
            return
        }
        guard let passDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else {
            inflight.signal()
            return
        }
        commandBuffer.label = "RemoteFrame"
        let consumed = frameBuffer.consume()
        var retained: TextureManager.Planes?
        do {
            retained = try encode(frame: consumed?.frame, into: commandBuffer, pass: passDescriptor, drawableSize: view.drawableSize)
        } catch {
            log.error("Render encode failed: \(error.localizedDescription)")
        }
        let isNew = consumed?.isNew ?? false
        commandBuffer.addCompletedHandler { [weak self, retained] buffer in
            _ = retained // keep CVMetalTextures alive until the GPU is done
            self?.recordCompletion(buffer, newFrame: isNew)
            self?.inflight.signal()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func recordCompletion(_ buffer: any MTLCommandBuffer, newFrame: Bool) {
        let gpuMs = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
        statsState.withLock { s in
            if gpuMs > 0 { s.gpu.add(gpuMs) }
            if newFrame { s.presented.record() }
        }
    }

    /// Encodes the frame (or a clear if nil) into `commandBuffer`. Returns the textures to retain.
    @discardableResult
    public func encode(
        frame: RenderFrame?,
        into commandBuffer: any MTLCommandBuffer,
        pass: MTLRenderPassDescriptor,
        drawableSize: CGSize
    ) throws -> TextureManager.Planes? {
        let p = presentation.withLock { $0 }
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = p.clearColor
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            throw RenderError.commandBufferUnavailable
        }
        defer { encoder.endEncoding() }
        guard let frame else { return nil }

        let planes = try textureManager.textures(for: frame.pixelBuffer)
        let layout = ViewportLayout(
            contentSize: CGSize(width: frame.width, height: frame.height),
            drawableSize: drawableSize,
            mode: p.mode,
            zoom: p.zoom,
            pan: p.pan,
            obscuredTop: p.obscuredTop,
            obscuredBottom: p.obscuredBottom
        )
        guard layout.isValid, let state = pipeline.state(layout: planes.layout, bicubic: layout.prefersBicubic) else {
            return planes
        }
        var quad = layout.ndcRect
        encoder.label = "RemoteDesktopQuad"
        encoder.setRenderPipelineState(state)
        encoder.setVertexBytes(&quad, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        for (index, texture) in planes.textures.enumerated() {
            encoder.setFragmentTexture(texture, index: index)
        }
        encoder.setFragmentSamplerState(pipeline.linearSampler, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        drawCursor(encoder: encoder, layout: layout, presentation: p)
        return planes
    }

    // MARK: Offscreen (tests & benchmarks)

    /// Renders `frame` into a new BGRA texture of `size` and waits for completion.
    /// Returns the texture and GPU time in milliseconds.
    public func renderOffscreen(frame: RenderFrame, size: CGSize) throws -> (any MTLTexture, Double) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: RenderPipeline.colorPixelFormat,
            width: Int(size.width),
            height: Int(size.height),
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor),
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { throw RenderError.commandBufferUnavailable }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        let planes = try encode(frame: frame, into: commandBuffer, pass: pass, drawableSize: size)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        withExtendedLifetime(planes) {}
        return (target, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
    }
}

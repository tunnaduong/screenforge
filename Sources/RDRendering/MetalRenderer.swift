import CoreGraphics
import CoreVideo
import Foundation
import Metal
import MetalKit
import os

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
        var clearColor = MTLClearColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1)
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
            pan: p.pan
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
            pan: p.pan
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

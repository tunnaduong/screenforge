import RDInput
import CoreVideo
import Foundation
import os
import RDCodec
import RDCore
import RDProtocol

public struct CaptureConfiguration: Sendable, Equatable {
    public var displayID: UInt32
    /// Output size in pixels (the capture is scaled by the system compositor, on the GPU).
    public var width: Int
    public var height: Int
    public var frameRate: Int
    public var showsCursor: Bool

    public init(displayID: UInt32, width: Int, height: Int, frameRate: Int = 60, showsCursor: Bool = true) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.showsCursor = showsCursor
    }
}

/// Delivers captured frames. `timestamp` is host monotonic nanoseconds.
public typealias CapturedFrameHandler = @Sendable (CVPixelBuffer, UInt64) -> Void

/// Something that produces screen images: ScreenCaptureKit on macOS, synthetic patterns in tests,
/// and (Phase 4) DXGI/PipeWire implementations on other agents.
public protocol FrameSource: AnyObject, Sendable {
    func displays() async throws -> [DisplayInfo]
    func start(configuration: CaptureConfiguration, handler: @escaping CapturedFrameHandler) async throws
    func update(configuration: CaptureConfiguration) async throws
    func stop() async
    /// Called if capture stops unexpectedly (display removed, permission revoked…).
    func setOnFailure(_ handler: @escaping @Sendable (any Error) -> Void)
}

/// Chooses the capture resolution for a client viewport (dynamic resolution).
public enum CaptureSizing {
    /// Fits the display's native pixels inside `viewport` (preserving aspect), never upscaling,
    /// clamped to `maxDimension`, with even dimensions (required by 4:2:0 encoders).
    public static func outputSize(nativeWidth: Int, nativeHeight: Int, viewportWidth: Int, viewportHeight: Int, maxDimension: Int = 4096) -> (width: Int, height: Int) {
        guard nativeWidth > 0, nativeHeight > 0 else { return (2, 2) }
        var scale = 1.0
        if viewportWidth > 0, viewportHeight > 0 {
            scale = min(Double(viewportWidth) / Double(nativeWidth), Double(viewportHeight) / Double(nativeHeight), 1)
        }
        scale = min(scale, Double(maxDimension) / Double(max(nativeWidth, nativeHeight)))
        func even(_ v: Double) -> Int { max(2, Int(v.rounded()) & ~1) }
        return (even(Double(nativeWidth) * scale), even(Double(nativeHeight) * scale))
    }
}

// MARK: - Synthetic source

/// Generates an animated test pattern. Used by tests, benchmarks and `--test-pattern` (no
/// Screen Recording permission required).
public final class SyntheticFrameSource: FrameSource, @unchecked Sendable {
    public static let displayID: UInt32 = 1
    private let nativeWidth: Int
    private let nativeHeight: Int
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).synthetic", qos: .userInteractive)
    private var timer: (any DispatchSourceTimer)?
    private var generator: TestPatternGenerator?
    private var handler: CapturedFrameHandler?
    private var index = 0

    public init(width: Int = 1920, height: Int = 1080) {
        nativeWidth = width
        nativeHeight = height
    }

    public func displays() async throws -> [DisplayInfo] {
        [DisplayInfo(id: Self.displayID, name: "Test Pattern", pixelWidth: UInt32(nativeWidth), pixelHeight: UInt32(nativeHeight), scale: 1, originX: 0, originY: 0, isMain: true)]
    }

    public func start(configuration: CaptureConfiguration, handler: @escaping CapturedFrameHandler) async throws {
        let generator = try TestPatternGenerator(width: configuration.width, height: configuration.height)
        queue.sync {
            self.generator = generator
            self.handler = handler
            schedule(fps: configuration.frameRate)
        }
    }

    public func update(configuration: CaptureConfiguration) async throws {
        let generator = try TestPatternGenerator(width: configuration.width, height: configuration.height)
        queue.sync {
            self.generator = generator
            schedule(fps: configuration.frameRate)
        }
    }

    private func schedule(fps: Int) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = 1.0 / Double(max(fps, 1))
        t.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let generator, let handler else { return }
        index += 1
        if let frame = try? generator.frame(index: index) {
            handler(frame, MonotonicClock.nowNanos())
        }
    }

    public func stop() async {
        queue.sync {
            timer?.cancel()
            timer = nil
            handler = nil
        }
    }

    public func setOnFailure(_: @escaping @Sendable (any Error) -> Void) {}
}

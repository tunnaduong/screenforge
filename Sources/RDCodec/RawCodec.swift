import CoreVideo
import Foundation
import os
import RDCore
import RDProtocol
import VideoToolbox

/// Uncompressed BGRA "codec" for debugging and pipeline tests. Never used on real networks
/// by default — 1080p60 raw is ~4 Gbit/s.
public final class RawVideoEncoder: VideoEncoder, @unchecked Sendable {
    public private(set) var configuration: EncoderConfiguration
    private let handler: EncodedFrameHandler
    private var frameCounter: UInt64 = 0
    private var transfer: VTPixelTransferSession?
    private var conversionPool: CVPixelBufferPool?
    private let lock = NSLock()

    public init(configuration: EncoderConfiguration, handler: @escaping EncodedFrameHandler) {
        self.configuration = configuration
        self.handler = handler
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, timestamp: UInt64, forceKeyframe _: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        let bgra = try convertToBGRA(pixelBuffer)
        CVPixelBufferLockBaseAddress(bgra, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(bgra, .readOnly) }
        let width = CVPixelBufferGetWidth(bgra)
        let height = CVPixelBufferGetHeight(bgra)
        let rowBytes = width * 4
        let stride = CVPixelBufferGetBytesPerRow(bgra)
        guard let base = CVPixelBufferGetBaseAddress(bgra) else { throw CodecError.invalidFrame("no base address") }
        var payload = Data(count: rowBytes * height)
        payload.withUnsafeMutableBytes { dst in
            guard let d = dst.baseAddress else { return }
            for y in 0..<height {
                memcpy(d + y * rowBytes, base + y * stride, rowBytes)
            }
        }
        let frame = RemoteFrame(
            codec: .raw,
            width: UInt32(width),
            height: UInt32(height),
            pixelFormat: .bgra8,
            timestamp: timestamp,
            frameID: frameCounter,
            flags: .keyframe,
            payload: payload
        )
        frameCounter += 1
        handler(frame)
    }

    private func convertToBGRA(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        if CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA { return source }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        if transfer == nil {
            var session: VTPixelTransferSession?
            let status = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
            guard status == noErr else { throw CodecError.sessionCreationFailed(status) }
            transfer = session
        }
        if !PixelBufferPools.pool(conversionPool, matchesWidth: width, height: height) {
            conversionPool = try PixelBufferPools.makeBGRAPool(width: width, height: height)
        }
        guard let transfer, let pool = conversionPool else { throw CodecError.invalidFrame("conversion unavailable") }
        let destination = try PixelBufferPools.buffer(from: pool)
        let status = VTPixelTransferSessionTransferImage(transfer, from: source, to: destination)
        guard status == noErr else { throw CodecError.encodeFailed(status) }
        return destination
    }

    public func updateBitrate(_: Int) {}
    public func updateFrameRate(_ fps: Int) { configuration.frameRate = fps }
    public func flush() {}
    public func invalidate() {
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }
}

public final class RawVideoDecoder: VideoDecoder, @unchecked Sendable {
    public let codec: VideoCodec = .raw
    private var pool: CVPixelBufferPool?
    private let lock = NSLock()

    public init() {}

    public func reset() {
        lock.lock()
        pool = nil
        lock.unlock()
    }

    public func decode(_ frame: RemoteFrame) async throws -> DecodedFrame {
        try decodeSync(frame)
    }

    public func decodeSync(_ frame: RemoteFrame) throws -> DecodedFrame {
        lock.lock()
        defer { lock.unlock() }
        let start = MonotonicClock.nowNanos()
        guard frame.pixelFormat == .bgra8 else { throw CodecError.invalidFrame("raw frames must be BGRA") }
        let width = Int(frame.width), height = Int(frame.height)
        let rowBytes = width * 4
        guard frame.payload.count == rowBytes * height else { throw CodecError.invalidFrame("payload size mismatch") }
        if !PixelBufferPools.pool(pool, matchesWidth: width, height: height) {
            pool = try PixelBufferPools.makeBGRAPool(width: width, height: height)
        }
        guard let pool else { throw CodecError.invalidFrame("no pool") }
        let buffer = try PixelBufferPools.buffer(from: pool)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CodecError.invalidFrame("no base address") }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        frame.payload.withUnsafeBytes { src in
            guard let s = src.baseAddress else { return }
            for y in 0..<height {
                memcpy(base + y * stride, s + y * rowBytes, rowBytes)
            }
        }
        return DecodedFrame(
            pixelBuffer: buffer,
            frameID: frame.frameID,
            captureTimestamp: frame.timestamp,
            decodeDurationMs: MonotonicClock.millis(since: start),
            streamID: frame.streamID
        )
    }
}

/// Helpers for IOSurface-backed, Metal-compatible pixel buffer pools (reused, never per-frame allocated).
public enum PixelBufferPools {
    public static func makePool(width: Int, height: Int, pixelFormat: OSType, minimumCount: Int = 3) throws -> CVPixelBufferPool {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: minimumCount]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw CodecError.pixelBufferAllocationFailed(status) }
        return pool
    }

    public static func makeBGRAPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        try makePool(width: width, height: height, pixelFormat: kCVPixelFormatType_32BGRA)
    }

    public static func buffer(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw CodecError.pixelBufferAllocationFailed(status) }
        return buffer
    }

    static func pool(_ pool: CVPixelBufferPool?, matchesWidth width: Int, height: Int) -> Bool {
        guard let pool,
              let attrs = CVPixelBufferPoolGetPixelBufferAttributes(pool) as? [CFString: Any],
              let w = attrs[kCVPixelBufferWidthKey] as? Int,
              let h = attrs[kCVPixelBufferHeightKey] as? Int
        else { return false }
        return w == width && h == height
    }
}

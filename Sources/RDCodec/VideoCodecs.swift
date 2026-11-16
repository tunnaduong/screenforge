import CoreMedia
import CoreVideo
import Foundation
import RDProtocol
import VideoToolbox

public enum CodecError: Error, LocalizedError, Equatable {
    case unsupportedCodec(VideoCodec)
    case sessionCreationFailed(OSStatus)
    case encodeFailed(OSStatus)
    case decodeFailed(OSStatus)
    /// A delta frame arrived before any keyframe (or after a decoder reset).
    case awaitingKeyframe
    /// The decoder accepted the frame but produced no image (e.g. dropped by VideoToolbox).
    case noOutput
    case invalidFrame(String)
    case pixelBufferAllocationFailed(CVReturn)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedCodec(c): "\(c) is not supported on this device."
        case let .sessionCreationFailed(s): "Could not create codec session (\(s))."
        case let .encodeFailed(s): "Encoding failed (\(s))."
        case let .decodeFailed(s): "Decoding failed (\(s))."
        case .awaitingKeyframe: "Waiting for a keyframe."
        case .noOutput: "Decoder produced no output."
        case let .invalidFrame(reason): "Invalid frame: \(reason)"
        case let .pixelBufferAllocationFailed(r): "Pixel buffer allocation failed (\(r))."
        }
    }
}

/// A decoded image ready for the GPU. The pixel buffer is IOSurface-backed and Metal-compatible
/// so the renderer can wrap it as textures without a CPU copy.
public struct DecodedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let frameID: UInt64
    /// Host capture timestamp (ns, host monotonic clock).
    public let captureTimestamp: UInt64
    public let decodeDurationMs: Double
    public let streamID: UInt8

    public init(pixelBuffer: CVPixelBuffer, frameID: UInt64, captureTimestamp: UInt64, decodeDurationMs: Double, streamID: UInt8 = 0) {
        self.pixelBuffer = pixelBuffer
        self.frameID = frameID
        self.captureTimestamp = captureTimestamp
        self.decodeDurationMs = decodeDurationMs
        self.streamID = streamID
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
}

/// Decodes `RemoteFrame`s into GPU-ready images.
public protocol VideoDecoder: AnyObject, Sendable {
    var codec: VideoCodec { get }
    func decode(_ frame: RemoteFrame) async throws -> DecodedFrame
    /// Drops decoder state; the next frame must be a keyframe.
    func reset()
}

public struct EncoderConfiguration: Sendable, Equatable {
    public var codec: VideoCodec
    public var width: Int
    public var height: Int
    public var frameRate: Int
    /// Average target bitrate, bits per second.
    public var bitrate: Int

    public init(codec: VideoCodec, width: Int, height: Int, frameRate: Int = 60, bitrate: Int = 12_000_000) {
        self.codec = codec
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.bitrate = bitrate
    }

    /// Reasonable default bitrate for a resolution at 60 fps (screen content compresses well).
    public static func defaultBitrate(width: Int, height: Int, codec: VideoCodec) -> Int {
        let pixels = Double(width * height)
        let bitsPerPixel = codec == .hevc ? 0.06 : 0.09
        return Int(min(max(pixels * 60 * bitsPerPixel / 8, 2_000_000), 60_000_000))
    }
}

public typealias EncodedFrameHandler = @Sendable (RemoteFrame) -> Void

/// Encodes captured frames. Output is delivered asynchronously through the handler given at creation.
public protocol VideoEncoder: AnyObject, Sendable {
    var configuration: EncoderConfiguration { get }
    func encode(_ pixelBuffer: CVPixelBuffer, timestamp: UInt64, forceKeyframe: Bool) throws
    func updateBitrate(_ bitsPerSecond: Int)
    func updateFrameRate(_ fps: Int)
    /// Blocks until all pending frames have been emitted.
    func flush()
    func invalidate()
}

public enum CodecFactory {
    /// Codecs this device can hardware-decode, in preference order.
    public static func supportedDecodeCodecs() -> [VideoCodec] {
        var codecs: [VideoCodec] = []
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { codecs.append(.hevc) }
        codecs.append(.h264) // always available (hardware on all Apple Silicon)
        codecs.append(.raw)
        return codecs
    }

    public static func makeDecoder(for codec: VideoCodec) throws -> any VideoDecoder {
        switch codec {
        case .h264, .hevc: return VideoToolboxDecoder(codec: codec)
        case .raw: return RawVideoDecoder()
        case .av1: throw CodecError.unsupportedCodec(codec)
        }
    }

    public static func makeEncoder(configuration: EncoderConfiguration, handler: @escaping EncodedFrameHandler) throws -> any VideoEncoder {
        switch configuration.codec {
        case .h264, .hevc: return try VideoToolboxEncoder(configuration: configuration, handler: handler)
        case .raw: return RawVideoEncoder(configuration: configuration, handler: handler)
        case .av1: throw CodecError.unsupportedCodec(.av1)
        }
    }
}

/// Small reference box for values written inside VideoToolbox callbacks.
final class CallbackBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

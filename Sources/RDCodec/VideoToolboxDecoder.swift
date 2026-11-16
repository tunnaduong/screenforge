import CoreMedia
import CoreVideo
import Foundation
import RDCore
import RDProtocol
import VideoToolbox

/// Hardware H.264 / HEVC decoder producing Metal-compatible 4:2:0 full-range pixel buffers.
///
/// Decoding is synchronous inside VideoToolbox (no async flag) which gives the lowest latency
/// for one-frame-at-a-time interactive streams. Calls are serialized by an internal lock.
public final class VideoToolboxDecoder: VideoDecoder, @unchecked Sendable {
    public let codec: VideoCodec
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private let log = Log("decoder")

    public init(codec: VideoCodec) {
        self.codec = codec
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        tearDown()
    }

    private func tearDown() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil
        parameterSets = []
    }

    public func decode(_ frame: RemoteFrame) async throws -> DecodedFrame {
        try decodeSync(frame)
    }

    public func decodeSync(_ frame: RemoteFrame) throws -> DecodedFrame {
        guard frame.codec == codec else { throw CodecError.invalidFrame("codec mismatch") }
        lock.lock()
        defer { lock.unlock() }
        let start = MonotonicClock.nowNanos()

        if frame.isKeyframe, !frame.parameterSets.isEmpty, frame.parameterSets != parameterSets {
            try configure(with: frame.parameterSets)
        }
        guard let session, let formatDescription else { throw CodecError.awaitingKeyframe }

        let sample = try Self.makeSampleBuffer(payload: frame.payload, format: formatDescription)
        let output = CallbackBox<(OSStatus, CVImageBuffer?)>((noErr, nil))
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            output.value = (status, imageBuffer)
        }
        guard status == noErr else {
            // Corrupt stream or session invalidated (e.g. GPU reset): require a fresh keyframe.
            tearDown()
            throw CodecError.decodeFailed(status)
        }
        guard output.value.0 == noErr else {
            tearDown()
            throw CodecError.decodeFailed(output.value.0)
        }
        guard let image = output.value.1 else { throw CodecError.noOutput }
        return DecodedFrame(
            pixelBuffer: image,
            frameID: frame.frameID,
            captureTimestamp: frame.timestamp,
            decodeDurationMs: MonotonicClock.millis(since: start),
            streamID: frame.streamID
        )
    }

    private func configure(with sets: [Data]) throws {
        tearDown()
        let format = try Self.makeFormatDescription(codec: codec, parameterSets: sets)
        var spec: [CFString: Any] = [:]
        #if os(macOS)
        spec[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder] = true
        #endif
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else { throw CodecError.sessionCreationFailed(status) }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = newSession
        formatDescription = format
        parameterSets = sets
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        log.info("Decoder configured: \(codec) \(dims.width)x\(dims.height)")
    }

    static func makeFormatDescription(codec: VideoCodec, parameterSets sets: [Data]) throws -> CMVideoFormatDescription {
        guard !sets.isEmpty, sets.allSatisfy({ !$0.isEmpty }) else { throw CodecError.invalidFrame("missing parameter sets") }
        // Parameter-set pointers must all be valid simultaneously; copy into owned buffers.
        let buffers: [UnsafeMutablePointer<UInt8>] = sets.map { data in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
            data.copyBytes(to: p, count: data.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var format: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { sp in
                guard let pBase = pp.baseAddress, let sBase = sp.baseAddress else { return kCMFormatDescriptionError_InvalidParameter }
                if codec == .hevc {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: sets.count,
                        parameterSetPointers: pBase,
                        parameterSetSizes: sBase,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &format
                    )
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: sets.count,
                    parameterSetPointers: pBase,
                    parameterSetSizes: sBase,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        guard status == noErr, let format else { throw CodecError.invalidFrame("bad parameter sets (\(status))") }
        return format
    }

    static func makeSampleBuffer(payload: Data, format: CMFormatDescription) throws -> CMSampleBuffer {
        guard !payload.isEmpty else { throw CodecError.invalidFrame("empty payload") }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard status == noErr, let block else { throw CodecError.decodeFailed(status) }
        status = payload.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count)
        }
        guard status == noErr else { throw CodecError.decodeFailed(status) }

        var sample: CMSampleBuffer?
        var size = payload.count
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw CodecError.decodeFailed(status) }
        return sample
    }
}

import CoreMedia
import CoreVideo
import Foundation
import os
import RDCore
import RDProtocol
import VideoToolbox

/// Hardware H.264 / HEVC encoder tuned for interactive screen content:
/// real-time, no B-frames, low-latency rate control, keyframes only on demand.
public final class VideoToolboxEncoder: VideoEncoder, @unchecked Sendable {
    public private(set) var configuration: EncoderConfiguration
    private let session: VTCompressionSession
    private let handler: EncodedFrameHandler
    private let frameCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let log = Log("encoder")

    public init(configuration: EncoderConfiguration, handler: @escaping EncodedFrameHandler) throws {
        guard configuration.codec == .h264 || configuration.codec == .hevc else {
            throw CodecError.unsupportedCodec(configuration.codec)
        }
        self.configuration = configuration
        self.handler = handler
        let codecType = configuration.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        func create(lowLatency: Bool) -> (OSStatus, VTCompressionSession?) {
            var spec: [CFString: Any] = [:]
            #if os(macOS)
            spec[kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder] = true
            #endif
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(configuration.width),
                height: Int32(configuration.height),
                codecType: codecType,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
            return (status, session)
        }

        var (status, created) = create(lowLatency: true)
        if status != noErr || created == nil {
            (status, created) = create(lowLatency: false)
        }
        guard status == noErr, let created else { throw CodecError.sessionCreationFailed(status) }
        session = created
        applyProperties()
        VTCompressionSessionPrepareToEncodeFrames(session)
        log.info("Encoder ready: \(configuration.codec) \(configuration.width)x\(configuration.height) @\(configuration.frameRate)fps \(configuration.bitrate / 1000) kbps")
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    private func set(_ key: CFString, _ value: CFTypeRef) {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr { log.debug("Encoder property \(key) unsupported (\(status))") }
    }

    private func applyProperties() {
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        if configuration.codec == .hevc {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        }
        set(kVTCompressionPropertyKey_AverageBitRate, configuration.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.frameRate as CFNumber)
        // Keyframes are requested explicitly (new client, decoder recovery); keep the periodic
        // interval long so steady-state bandwidth stays low.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (configuration.frameRate * 120) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 120 as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, timestamp: UInt64, forceKeyframe: Bool) throws {
        let pts = CMTime(value: CMTimeValue(timestamp), timescale: 1_000_000_000)
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            self?.handleOutput(status: status, sampleBuffer: sampleBuffer, timestamp: timestamp)
        }
        guard status == noErr else { throw CodecError.encodeFailed(status) }
    }

    private func handleOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?, timestamp: UInt64) {
        guard status == noErr else {
            log.warning("Encode callback error \(status)")
            return
        }
        guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let block = CMSampleBufferGetDataBuffer(sampleBuffer)
        else { return } // frame dropped by the encoder

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        let length = CMBlockBufferGetDataLength(block)
        var payload = Data(count: length)
        let copyStatus = payload.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else {
            log.error("Failed to copy encoded bytes (\(copyStatus))")
            return
        }

        let dims = CMVideoFormatDescriptionGetDimensions(format)
        let frameID = frameCounter.withLock { c -> UInt64 in defer { c += 1 }; return c }
        let frame = RemoteFrame(
            codec: configuration.codec,
            width: UInt32(dims.width),
            height: UInt32(dims.height),
            pixelFormat: .yuv420BiPlanarFullRange,
            timestamp: timestamp,
            frameID: frameID,
            flags: isKeyframe ? .keyframe : [],
            parameterSets: isKeyframe ? Self.parameterSets(from: format, codec: configuration.codec) : [],
            payload: payload
        )
        handler(frame)
    }

    static func parameterSets(from format: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var count = 0
        var sets: [Data] = []
        if codec == .hevc {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr else { return [] }
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer {
                    sets.append(Data(bytes: pointer, count: size))
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr else { return [] }
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer {
                    sets.append(Data(bytes: pointer, count: size))
                }
            }
        }
        return sets
    }

    public func updateBitrate(_ bitsPerSecond: Int) {
        configuration.bitrate = bitsPerSecond
        set(kVTCompressionPropertyKey_AverageBitRate, bitsPerSecond as CFNumber)
    }

    public func updateFrameRate(_ fps: Int) {
        configuration.frameRate = fps
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
    }

    public func flush() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    public func invalidate() {
        VTCompressionSessionInvalidate(session)
    }
}

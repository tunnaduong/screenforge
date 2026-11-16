import Foundation

/// One encoded video frame as sent on the wire.
public struct RemoteFrame: Sendable, WireCodable, Equatable {
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Independently decodable (IDR / sync sample).
        public static let keyframe = Flags(rawValue: 1 << 0)
    }

    /// Identifies the display stream (multi-monitor "All Displays" sends several streams).
    public var streamID: UInt8
    public var codec: VideoCodec
    public var width: UInt32
    public var height: UInt32
    public var pixelFormat: PixelFormat
    /// Host monotonic capture time, nanoseconds.
    public var timestamp: UInt64
    public var frameID: UInt64
    public var flags: Flags
    /// Codec parameter sets (SPS/PPS, or VPS/SPS/PPS for HEVC). Present on keyframes.
    public var parameterSets: [Data]
    /// Codec payload. For H.264/HEVC: AVCC/HVCC length-prefixed (4-byte) NAL units.
    /// For raw: tightly packed rows.
    public var payload: Data

    public init(
        streamID: UInt8 = 0,
        codec: VideoCodec,
        width: UInt32,
        height: UInt32,
        pixelFormat: PixelFormat,
        timestamp: UInt64,
        frameID: UInt64,
        flags: Flags,
        parameterSets: [Data] = [],
        payload: Data
    ) {
        self.streamID = streamID
        self.codec = codec
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.timestamp = timestamp
        self.frameID = frameID
        self.flags = flags
        self.parameterSets = parameterSets
        self.payload = payload
    }

    public var isKeyframe: Bool { flags.contains(.keyframe) }

    public func encode(to w: inout BinaryWriter) {
        w.write(streamID)
        w.write(codec.rawValue)
        w.write(width)
        w.write(height)
        w.write(pixelFormat.rawValue)
        w.write(timestamp)
        w.write(frameID)
        w.write(flags.rawValue)
        w.writeArray(parameterSets) { $0.writeBlob($1) }
        w.writeBlob(payload)
    }

    public init(from r: inout BinaryReader) throws {
        streamID = try r.readUInt8()
        codec = try r.readEnum(VideoCodec.self, field: "codec")
        width = try r.readUInt32()
        height = try r.readUInt32()
        pixelFormat = try r.readEnum(PixelFormat.self, field: "pixelFormat")
        timestamp = try r.readUInt64()
        frameID = try r.readUInt64()
        flags = Flags(rawValue: try r.readUInt8())
        parameterSets = try r.readArray(maxCount: 16) { try $0.readBlob(maxLength: 64 * 1024) }
        payload = try r.readBlob()
        guard width > 0, height > 0, width <= 16384, height <= 16384 else {
            throw ProtocolError.invalidValue(field: "dimensions")
        }
    }
}

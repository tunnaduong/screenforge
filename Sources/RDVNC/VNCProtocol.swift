import Foundation

/// RFB (RFC 6143) constants and client→server message builders. All integers are big-endian.
public enum VNCProtocol {
    public enum SecurityType: UInt8, CaseIterable, Sendable {
        case invalid = 0
        case none = 1
        case vncAuthentication = 2
        case tight = 16
        case tls = 18
        case veNCrypt = 19
        /// Apple Remote Desktop (Diffie-Hellman + AES). Used by macOS Screen Sharing.
        case appleRemoteDesktop = 30
    }

    public enum ServerMessage: UInt8 {
        case framebufferUpdate = 0
        case setColourMapEntries = 1
        case bell = 2
        case serverCutText = 3
        case endOfContinuousUpdates = 150
        case fence = 248
    }

    public enum ClientMessage: UInt8 {
        case setPixelFormat = 0
        case setEncodings = 2
        case framebufferUpdateRequest = 3
        case keyEvent = 4
        case pointerEvent = 5
        case clientCutText = 6
        case enableContinuousUpdates = 150
        case fence = 248
    }

    public enum Encoding: Int32, CaseIterable, Sendable {
        case raw = 0
        case copyRect = 1
        case rre = 2
        case hextile = 5
        case zlib = 6
        case tight = 7
        case zrle = 16
        // Pseudo-encodings
        case desktopSize = -223
        case lastRect = -224
        case extendedDesktopSize = -308
        case fence = -312
        case continuousUpdates = -313
        case cursorPosition = -232
        case cursor = -239

        public var name: String {
            switch self {
            case .raw: "Raw"
            case .copyRect: "CopyRect"
            case .rre: "RRE"
            case .hextile: "Hextile"
            case .zlib: "Zlib"
            case .tight: "Tight"
            case .zrle: "ZRLE"
            case .desktopSize: "DesktopSize"
            case .lastRect: "LastRect"
            case .extendedDesktopSize: "ExtendedDesktopSize"
            case .fence: "Fence"
            case .continuousUpdates: "ContinuousUpdates"
            case .cursor: "Cursor"
            case .cursorPosition: "CursorPosition"
            }
        }
    }

    /// Default preference: Tight (JPEG for photos/video, zlib for UI) first, then ZRLE and the
    /// cheaper ones; plus the pseudo-encodings this client understands.
    public static let defaultEncodings: [Encoding] = [
        .tight, .zrle, .copyRect, .hextile, .zlib, .rre, .raw,
        .extendedDesktopSize, .desktopSize, .lastRect, .continuousUpdates, .fence,
        .cursor, .cursorPosition,
    ]

    /// Tight JPEG quality pseudo-encoding (0 = smallest … 9 = best).
    public static func jpegQuality(_ level: Int) -> Int32 { -32 + Int32(min(max(level, 0), 9)) }
    /// Tight/zlib compression level pseudo-encoding (0 = fastest … 9 = smallest).
    public static func compressLevel(_ level: Int) -> Int32 { -256 + Int32(min(max(level, 0), 9)) }

    // MARK: Pixel format

    public struct PixelFormat: Equatable, Sendable {
        public var bitsPerPixel: UInt8
        public var depth: UInt8
        public var bigEndian: Bool
        public var trueColor: Bool
        public var redMax: UInt16
        public var greenMax: UInt16
        public var blueMax: UInt16
        public var redShift: UInt8
        public var greenShift: UInt8
        public var blueShift: UInt8

        /// 32-bit little-endian 0x00RRGGBB — byte order B,G,R,X in memory, which is exactly
        /// CoreVideo's `32BGRA`, so pixels go from the wire to the GPU without conversion.
        public static let bgrx32 = PixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: false, trueColor: true,
            redMax: 255, greenMax: 255, blueMax: 255, redShift: 16, greenShift: 8, blueShift: 0
        )

        public var bytes: [UInt8] {
            [
                bitsPerPixel, depth, bigEndian ? 1 : 0, trueColor ? 1 : 0,
                UInt8(redMax >> 8), UInt8(redMax & 0xFF),
                UInt8(greenMax >> 8), UInt8(greenMax & 0xFF),
                UInt8(blueMax >> 8), UInt8(blueMax & 0xFF),
                redShift, greenShift, blueShift, 0, 0, 0,
            ]
        }

        public init(bitsPerPixel: UInt8, depth: UInt8, bigEndian: Bool, trueColor: Bool, redMax: UInt16, greenMax: UInt16, blueMax: UInt16, redShift: UInt8, greenShift: UInt8, blueShift: UInt8) {
            self.bitsPerPixel = bitsPerPixel
            self.depth = depth
            self.bigEndian = bigEndian
            self.trueColor = trueColor
            self.redMax = redMax
            self.greenMax = greenMax
            self.blueMax = blueMax
            self.redShift = redShift
            self.greenShift = greenShift
            self.blueShift = blueShift
        }

        public init(bytes b: [UInt8]) throws {
            guard b.count >= 16 else { throw VNCError.malformed("pixel format") }
            self.init(
                bitsPerPixel: b[0], depth: b[1], bigEndian: b[2] != 0, trueColor: b[3] != 0,
                redMax: UInt16(b[4]) << 8 | UInt16(b[5]),
                greenMax: UInt16(b[6]) << 8 | UInt16(b[7]),
                blueMax: UInt16(b[8]) << 8 | UInt16(b[9]),
                redShift: b[10], greenShift: b[11], blueShift: b[12]
            )
        }
    }

    // MARK: Client messages

    public static func setPixelFormat(_ format: PixelFormat) -> [UInt8] {
        [ClientMessage.setPixelFormat.rawValue, 0, 0, 0] + format.bytes
    }

    public static func setEncodings(_ encodings: [Int32]) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.setEncodings.rawValue, 0]
        out.append(be16: UInt16(encodings.count))
        for e in encodings { out.append(be32: UInt32(bitPattern: e)) }
        return out
    }

    public static func enableContinuousUpdates(_ enable: Bool, width: UInt16, height: UInt16) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.enableContinuousUpdates.rawValue, enable ? 1 : 0]
        out.append(be16: 0); out.append(be16: 0); out.append(be16: width); out.append(be16: height)
        return out
    }

    public static func fence(flags: UInt32, payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.fence.rawValue, 0, 0, 0]
        out.append(be32: flags)
        out.append(UInt8(min(payload.count, 64)))
        return out + payload.prefix(64)
    }

    public static func framebufferUpdateRequest(incremental: Bool, x: UInt16 = 0, y: UInt16 = 0, width: UInt16, height: UInt16) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.framebufferUpdateRequest.rawValue, incremental ? 1 : 0]
        out.append(be16: x); out.append(be16: y); out.append(be16: width); out.append(be16: height)
        return out
    }

    public static func keyEvent(keysym: UInt32, down: Bool) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.keyEvent.rawValue, down ? 1 : 0, 0, 0]
        out.append(be32: keysym)
        return out
    }

    public static func pointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) -> [UInt8] {
        var out: [UInt8] = [ClientMessage.pointerEvent.rawValue, buttonMask]
        out.append(be16: x); out.append(be16: y)
        return out
    }

    /// RFB cut text is ISO-8859-1 with "\n" line endings.
    public static func clientCutText(_ text: String) -> [UInt8] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let latin1 = normalized.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        var out: [UInt8] = [ClientMessage.clientCutText.rawValue, 0, 0, 0]
        out.append(be32: UInt32(latin1.count))
        out.append(contentsOf: latin1)
        return out
    }
}

public enum VNCError: Error, LocalizedError, Equatable {
    case malformed(String)
    case unsupportedVersion(String)
    case unsupportedEncoding(Int32)
    case rectangleOutOfBounds
    case zlib(Int32)

    public var errorDescription: String? {
        switch self {
        case let .malformed(what): "The server sent malformed data (\(what))."
        case let .unsupportedVersion(v): "Unsupported RFB version \(v)."
        case let .unsupportedEncoding(e): "The server used an encoding that wasn't requested (\(e))."
        case .rectangleOutOfBounds: "The server sent a rectangle outside the screen."
        case let .zlib(code): "Decompression failed (\(code))."
        }
    }
}

extension Array where Element == UInt8 {
    mutating func append(be16 v: UInt16) {
        append(UInt8(v >> 8)); append(UInt8(v & 0xFF))
    }

    mutating func append(be32 v: UInt32) {
        append(UInt8(v >> 24)); append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8(v & 0xFF))
    }
}

import CoreVideo
import CZlib
import Foundation
import RDConnection
@testable import RDVNC

/// Minimal RFB 3.8 server used to exercise the client end-to-end without a real machine.
final class FakeVNCServer: @unchecked Sendable {
    enum ClientMessage: Equatable {
        case setPixelFormat([UInt8])
        case setEncodings([Int32])
        case updateRequest(incremental: Bool, x: Int, y: Int, w: Int, h: Int)
        case key(down: Bool, keysym: UInt32)
        case pointer(mask: UInt8, x: Int, y: Int)
        case cutText(String)
        case enableContinuous(Bool, w: Int, h: Int)
        case fence(flags: UInt32, payload: [UInt8])
    }

    let stream: MemoryByteStream
    let width: Int
    let height: Int
    let password: String?

    init(stream: MemoryByteStream, width: Int, height: Int, password: String? = nil) {
        self.stream = stream
        self.width = width
        self.height = height
        self.password = password
    }

    func handshake(name: String = "Fake Desktop") async throws {
        stream.write(Array("RFB 003.008\n".utf8))
        _ = try await stream.readBytes(12)
        let type: UInt8 = password == nil ? 1 : 2
        stream.write([1, type])
        let chosen = try await stream.readUInt8()
        guard chosen == type else { throw VNCError.malformed("client chose \(chosen)") }
        if let password {
            let challenge = (0..<16).map { UInt8($0 * 17) }
            stream.write(challenge)
            let response = try await stream.readBytes(16)
            let expected = try VNCAuthenticator.vncResponse(challenge: challenge, password: password)
            if response != expected {
                let reason = Array("Wrong password".utf8)
                var out: [UInt8] = [0, 0, 0, 1]
                out.append(be32: UInt32(reason.count))
                stream.write(out + reason)
                stream.close()
                return
            }
        }
        stream.write([0, 0, 0, 0]) // SecurityResult OK
        _ = try await stream.readUInt8() // ClientInit
        var init_: [UInt8] = []
        init_.append(be16: UInt16(width))
        init_.append(be16: UInt16(height))
        init_ += VNCProtocol.PixelFormat.bgrx32.bytes
        let nameBytes = Array(name.utf8)
        init_.append(be32: UInt32(nameBytes.count))
        stream.write(init_ + nameBytes)
    }

    func readMessage() async throws -> ClientMessage {
        let type = try await stream.readUInt8()
        switch type {
        case 0:
            _ = try await stream.readBytes(3)
            return .setPixelFormat(try await stream.readBytes(16))
        case 2:
            _ = try await stream.readBytes(1)
            let n = Int(try await stream.readUInt16())
            var e: [Int32] = []
            for _ in 0..<n { e.append(try await stream.readInt32()) }
            return .setEncodings(e)
        case 3:
            let inc = try await stream.readUInt8() != 0
            let x = Int(try await stream.readUInt16()), y = Int(try await stream.readUInt16())
            let w = Int(try await stream.readUInt16()), h = Int(try await stream.readUInt16())
            return .updateRequest(incremental: inc, x: x, y: y, w: w, h: h)
        case 4:
            let down = try await stream.readUInt8() != 0
            _ = try await stream.readBytes(2)
            return .key(down: down, keysym: try await stream.readUInt32())
        case 5:
            let mask = try await stream.readUInt8()
            return .pointer(mask: mask, x: Int(try await stream.readUInt16()), y: Int(try await stream.readUInt16()))
        case 6:
            _ = try await stream.readBytes(3)
            let n = Int(try await stream.readUInt32())
            return .cutText(String(bytes: try await stream.readBytes(n), encoding: .isoLatin1) ?? "")
        case 150:
            let enable = try await stream.readUInt8() != 0
            _ = try await stream.readBytes(4)
            return .enableContinuous(enable, w: Int(try await stream.readUInt16()), h: Int(try await stream.readUInt16()))
        case 248:
            _ = try await stream.readBytes(3)
            let flags = try await stream.readUInt32()
            let n = Int(try await stream.readUInt8())
            return .fence(flags: flags, payload: try await stream.readBytes(n))
        default:
            throw VNCError.malformed("unknown client message \(type)")
        }
    }

    struct Rect {
        var x: Int, y: Int, w: Int, h: Int
        var encoding: Int32
        var payload: [UInt8]
    }

    func sendUpdate(_ rects: [Rect]) {
        var out: [UInt8] = [0, 0]
        out.append(be16: UInt16(rects.count))
        for r in rects {
            out.append(be16: UInt16(r.x)); out.append(be16: UInt16(r.y))
            out.append(be16: UInt16(r.w)); out.append(be16: UInt16(r.h))
            out.append(be32: UInt32(bitPattern: r.encoding))
            out += r.payload
        }
        stream.write(out)
    }

    func sendCutText(_ text: String) {
        let bytes = Array(text.data(using: .isoLatin1) ?? Data())
        var out: [UInt8] = [3, 0, 0, 0]
        out.append(be32: UInt32(bytes.count))
        stream.write(out + bytes)
    }

    // MARK: Encoders

    static func rawPixels(count: Int, color: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count * 4)
        for _ in 0..<count {
            out += [UInt8(color & 0xFF), UInt8((color >> 8) & 0xFF), UInt8((color >> 16) & 0xFF), 0]
        }
        return out
    }

    static func cpixel(_ color: UInt32) -> [UInt8] {
        [UInt8(color & 0xFF), UInt8((color >> 8) & 0xFF), UInt8((color >> 16) & 0xFF)]
    }

    static func pixel(_ color: UInt32) -> [UInt8] { cpixel(color) + [0] }
}

/// Persistent deflate stream (ZRLE uses one zlib stream per connection).
final class Deflater {
    private let stream: UnsafeMutablePointer<z_stream>

    init() {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        deflateInit_(stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    }

    deinit {
        deflateEnd(stream)
        stream.deallocate()
    }

    func compress(_ input: [UInt8]) -> [UInt8] {
        var input = input
        var output = [UInt8](repeating: 0, count: input.count * 2 + 128)
        let produced: Int = input.withUnsafeMutableBufferPointer { inBuf in
            output.withUnsafeMutableBufferPointer { outBuf in
                stream.pointee.next_in = inBuf.baseAddress
                stream.pointee.avail_in = uInt(inBuf.count)
                stream.pointee.next_out = outBuf.baseAddress
                stream.pointee.avail_out = uInt(outBuf.count)
                deflate(stream, Z_SYNC_FLUSH)
                return outBuf.count - Int(stream.pointee.avail_out)
            }
        }
        return Array(output[0..<produced])
    }

    func zrlePayload(_ tileData: [UInt8]) -> [UInt8] {
        let compressed = compress(tileData)
        var out: [UInt8] = []
        out.append(be32: UInt32(compressed.count))
        return out + compressed
    }
}

/// Captures frames presented by the connection.
final class CapturingSink: FrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [CVPixelBuffer] = []

    func present(_ pixelBuffer: CVPixelBuffer, frameID _: UInt64) {
        lock.withLock { buffers.append(pixelBuffer) }
    }

    var count: Int { lock.withLock { buffers.count } }
    var last: CVPixelBuffer? { lock.withLock { buffers.last } }

    func waitForFrames(_ n: Int, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if count >= n { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return count >= n
    }

    /// 0x00RRGGBB at (x, y) of the newest frame.
    func color(x: Int, y: Int) -> UInt32? {
        guard let buffer = last else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        return base.load(fromByteOffset: y * stride + x * 4, as: UInt32.self).littleEndian & 0x00FF_FFFF
    }
}

import CoreGraphics
import CZlib
import Foundation
import ImageIO
import RDConnection

// MARK: - Zlib

/// A persistent zlib inflate stream (RFB Zlib/ZRLE/Tight keep their streams for the whole
/// connection). The output buffer is reused across rectangles: no per-frame allocation.
final class ZlibInflater {
    private let stream: UnsafeMutablePointer<z_stream>
    private var output: UnsafeMutableRawPointer
    private var outputCapacity: Int

    init() throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deallocate()
            throw VNCError.zlib(status)
        }
        outputCapacity = 256 * 1024
        output = .allocate(byteCount: outputCapacity, alignment: 16)
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
        output.deallocate()
    }

    func reset() {
        inflateReset(stream)
    }

    private func grow(to size: Int, keeping used: Int) {
        var newCapacity = outputCapacity
        while newCapacity < size { newCapacity *= 2 }
        let newOutput = UnsafeMutableRawPointer.allocate(byteCount: newCapacity, alignment: 16)
        if used > 0 { newOutput.copyMemory(from: output, byteCount: used) }
        output.deallocate()
        output = newOutput
        outputCapacity = newCapacity
    }

    /// Inflates all of `input` (which ends at a sync-flush point). The returned buffer stays valid
    /// until the next call.
    func inflate(_ input: UnsafeRawBufferPointer, sizeHint: Int) throws -> UnsafeRawBufferPointer {
        if outputCapacity < sizeHint { grow(to: sizeHint, keeping: 0) }
        guard let inBase = input.baseAddress, !input.isEmpty else { return UnsafeRawBufferPointer(start: output, count: 0) }
        stream.pointee.next_in = UnsafeMutablePointer(mutating: inBase.assumingMemoryBound(to: Bytef.self))
        stream.pointee.avail_in = uInt(input.count)
        var produced = 0
        repeat {
            if produced == outputCapacity { grow(to: outputCapacity * 2, keeping: produced) }
            stream.pointee.next_out = (output + produced).assumingMemoryBound(to: Bytef.self)
            stream.pointee.avail_out = uInt(outputCapacity - produced)
            let status = CZlib.inflate(stream, Z_SYNC_FLUSH)
            produced = outputCapacity - Int(stream.pointee.avail_out)
            guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { throw VNCError.zlib(status) }
            if status == Z_BUF_ERROR, stream.pointee.avail_in == 0 { break }
        } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        stream.pointee.next_in = nil
        return UnsafeRawBufferPointer(start: output, count: produced)
    }
}

// MARK: - Byte cursor

/// Bounds-checked sequential reader over raw memory. Checks happen once per tile/run, not per byte,
/// so it stays fast even in unoptimized builds.
struct ByteCursor {
    private var p: UnsafePointer<UInt8>
    private let end: UnsafePointer<UInt8>

    private static let emptyByte = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)

    init(_ buffer: UnsafeRawBufferPointer) {
        let start = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(Self.emptyByte)
        p = start
        end = start + (buffer.baseAddress == nil ? 0 : buffer.count)
    }

    var remaining: Int { end - p }

    @inline(__always) func need(_ n: Int) throws {
        guard end - p >= n else { throw VNCError.malformed("compressed data truncated") }
    }

    @inline(__always) mutating func u8() throws -> UInt8 {
        try need(1)
        defer { p += 1 }
        return p.pointee
    }

    /// Caller has checked `need(3)`.
    @inline(__always) mutating func cpixelUnchecked() -> UInt32 {
        defer { p += 3 }
        return UInt32(p[0]) | UInt32(p[1]) << 8 | UInt32(p[2]) << 16 | 0xFF00_0000
    }

    @inline(__always) mutating func cpixel() throws -> UInt32 {
        try need(3)
        return cpixelUnchecked()
    }

    /// Tight TPIXEL: R, G, B byte order.
    @inline(__always) mutating func tpixelUnchecked() -> UInt32 {
        defer { p += 3 }
        return UInt32(p[0]) << 16 | UInt32(p[1]) << 8 | UInt32(p[2]) | 0xFF00_0000
    }

    mutating func bytes(_ n: Int) throws -> UnsafePointer<UInt8> {
        try need(n)
        defer { p += n }
        return p
    }

    mutating func runLength() throws -> Int {
        var length = 1
        while true {
            let b = try u8()
            length += Int(b)
            if b != 255 { return length }
            guard length < 1 << 26 else { throw VNCError.malformed("run length") }
        }
    }
}

// MARK: - Decoder

/// Decodes rectangle payloads into the framebuffer. Owns per-connection decoder state
/// (zlib streams). Used only from the connection's receive task.
final class VNCDecoder {
    private var zlibStream: ZlibInflater?
    private var zrleStream: ZlibInflater?
    private var tightStreams: [ZlibInflater?] = [nil, nil, nil, nil]
    private var tightRowBuffer: [UInt8] = []

    static let bytesPerPixel = 4

    func decode(_ encoding: VNCProtocol.Encoding, rect r: VNCRect, stream: any ByteStream, framebuffer fb: VNCFramebuffer) async throws {
        switch encoding {
        case .raw:
            try fb.validate(r)
            try await stream.withBytes(r.width * r.height * Self.bytesPerPixel) { try fb.write(r, from: $0) }

        case .copyRect:
            let sx = Int(try await stream.readUInt16())
            let sy = Int(try await stream.readUInt16())
            try fb.copy(from: sx, sy, to: r)

        case .rre:
            try fb.validate(r)
            let count = Int(try await stream.readUInt32())
            guard count <= r.width * r.height else { throw VNCError.malformed("RRE count") }
            try fb.fill(r, color: try await readPixel(stream))
            try await stream.withBytes(count * 12) { raw in
                for i in 0..<count {
                    let o = i * 12
                    let color = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian | 0xFF00_0000
                    let sub = VNCRect(
                        x: r.x + Int(raw[o + 4]) << 8 | Int(raw[o + 5]),
                        y: r.y + Int(raw[o + 6]) << 8 | Int(raw[o + 7]),
                        width: Int(raw[o + 8]) << 8 | Int(raw[o + 9]),
                        height: Int(raw[o + 10]) << 8 | Int(raw[o + 11])
                    )
                    try fb.fill(sub, color: color)
                }
            }

        case .hextile:
            try await decodeHextile(r, stream: stream, fb: fb)

        case .zlib:
            try fb.validate(r)
            let length = Int(try await stream.readUInt32())
            if zlibStream == nil { zlibStream = try ZlibInflater() }
            guard let inflater = zlibStream else { return }
            try await stream.withBytes(length) { compressed in
                let raw = try inflater.inflate(compressed, sizeHint: r.width * r.height * Self.bytesPerPixel)
                try fb.write(r, from: raw)
            }

        case .zrle:
            try fb.validate(r)
            let length = Int(try await stream.readUInt32())
            if zrleStream == nil { zrleStream = try ZlibInflater() }
            guard let inflater = zrleStream else { return }
            try await stream.withBytes(length) { compressed in
                let data = try inflater.inflate(compressed, sizeHint: r.width * r.height * 3 + 4096)
                try Self.decodeZRLE(r, data: data, fb: fb)
            }

        case .tight:
            try await decodeTight(r, stream: stream, fb: fb)

        default:
            break // pseudo-encodings are handled by the connection
        }
    }

    private func readPixel(_ stream: any ByteStream) async throws -> UInt32 {
        try await stream.withBytes(4) { $0.loadUnaligned(as: UInt32.self).littleEndian | 0xFF00_0000 }
    }

    // MARK: Hextile

    private func decodeHextile(_ r: VNCRect, stream: any ByteStream, fb: VNCFramebuffer) async throws {
        try fb.validate(r)
        var background: UInt32 = 0xFF00_0000
        var foreground: UInt32 = 0xFFFF_FFFF
        var ty = r.y
        while ty < r.y + r.height {
            let th = min(16, r.y + r.height - ty)
            var tx = r.x
            while tx < r.x + r.width {
                let tw = min(16, r.x + r.width - tx)
                let tile = VNCRect(x: tx, y: ty, width: tw, height: th)
                let sub = try await stream.readUInt8()
                if sub & 1 != 0 { // Raw
                    try await stream.withBytes(tw * th * 4) { try fb.write(tile, from: $0) }
                } else {
                    if sub & 2 != 0 { background = try await readPixel(stream) }
                    try fb.fill(tile, color: background)
                    if sub & 4 != 0 { foreground = try await readPixel(stream) }
                    if sub & 8 != 0 {
                        let count = Int(try await stream.readUInt8())
                        let coloured = sub & 16 != 0
                        let fg = foreground
                        try await stream.withBytes(count * (coloured ? 6 : 2)) { raw in
                            var o = 0
                            for _ in 0..<count {
                                var color = fg
                                if coloured {
                                    color = raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian | 0xFF00_0000
                                    o += 4
                                }
                                let xy = raw[o], wh = raw[o + 1]
                                o += 2
                                let s = VNCRect(x: tx + Int(xy >> 4), y: ty + Int(xy & 0xF), width: Int(wh >> 4) + 1, height: Int(wh & 0xF) + 1)
                                guard s.x + s.width <= tx + tw, s.y + s.height <= ty + th else { throw VNCError.rectangleOutOfBounds }
                                try fb.fill(s, color: color)
                            }
                        }
                    }
                }
                tx += 16
            }
            ty += 16
        }
    }

    // MARK: ZRLE

    static func decodeZRLE(_ r: VNCRect, data: UnsafeRawBufferPointer, fb: VNCFramebuffer) throws {
        var c = ByteCursor(data)
        var palette = [UInt32](repeating: 0, count: 128)
        let stride = fb.width
        var ty = r.y
        while ty < r.y + r.height {
            let th = min(64, r.y + r.height - ty)
            var tx = r.x
            while tx < r.x + r.width {
                let tw = min(64, r.x + r.width - tx)
                let origin = fb.pixels + ty * stride + tx
                let sub = Int(try c.u8())
                switch sub {
                case 0: // raw CPIXELs
                    try c.need(tw * th * 3)
                    for y in 0..<th {
                        let row = origin + y * stride
                        for x in 0..<tw { row[x] = c.cpixelUnchecked() }
                    }
                case 1: // solid
                    let color = try c.cpixel()
                    for y in 0..<th { (origin + y * stride).update(repeating: color, count: tw) }
                case 2...16: // packed palette
                    try c.need(sub * 3)
                    for i in 0..<sub { palette[i] = c.cpixelUnchecked() }
                    let bits = sub == 2 ? 1 : (sub <= 4 ? 2 : 4)
                    let mask = (1 << bits) - 1
                    let rowBytes = (tw * bits + 7) / 8
                    let packed = try c.bytes(rowBytes * th)
                    try palette.withUnsafeBufferPointer { pal in
                        for y in 0..<th {
                            let row = origin + y * stride
                            let src = packed + y * rowBytes
                            for x in 0..<tw {
                                let bitOffset = x * bits
                                let index = (Int(src[bitOffset >> 3]) >> (8 - bits - (bitOffset & 7))) & mask
                                guard index < sub else { throw VNCError.malformed("ZRLE palette index") }
                                row[x] = pal[index]
                            }
                        }
                    }
                case 128: // plain RLE
                    try fillRuns(origin: origin, stride: stride, width: tw, height: th) { try (c.cpixel(), c.runLength()) }
                case 130...255: // palette RLE
                    let size = sub - 128
                    try c.need(size * 3)
                    for i in 0..<size { palette[i] = c.cpixelUnchecked() }
                    try fillRuns(origin: origin, stride: stride, width: tw, height: th) {
                        let index = Int(try c.u8())
                        guard index & 127 < size else { throw VNCError.malformed("ZRLE palette index") }
                        return (palette[index & 127], index & 128 != 0 ? try c.runLength() : 1)
                    }
                default:
                    throw VNCError.malformed("ZRLE subencoding \(sub)")
                }
                fb.markDirty(VNCRect(x: tx, y: ty, width: tw, height: th))
                tx += 64
            }
            ty += 64
        }
    }

    /// Fills a tile in raster order with runs; each run is written as at most a few row segments.
    @inline(__always)
    private static func fillRuns(
        origin: UnsafeMutablePointer<UInt32>,
        stride: Int,
        width: Int,
        height: Int,
        _ next: () throws -> (UInt32, Int)
    ) throws {
        let total = width * height
        var x = 0, y = 0, done = 0
        while done < total {
            var (color, length) = try next()
            guard length <= total - done else { throw VNCError.malformed("ZRLE run overflow") }
            done += length
            while length > 0 {
                let n = min(length, width - x)
                (origin + y * stride + x).update(repeating: color, count: n)
                length -= n
                x += n
                if x == width {
                    x = 0
                    y += 1
                }
            }
        }
    }

    // MARK: Tight

    private func tightStream(_ id: Int) throws -> ZlibInflater {
        if let s = tightStreams[id] { return s }
        let s = try ZlibInflater()
        tightStreams[id] = s
        return s
    }

    private static func readCompactLength(_ stream: any ByteStream) async throws -> Int {
        let b0 = Int(try await stream.readUInt8())
        var length = b0 & 0x7F
        if b0 & 0x80 != 0 {
            let b1 = Int(try await stream.readUInt8())
            length |= (b1 & 0x7F) << 7
            if b1 & 0x80 != 0 {
                length |= Int(try await stream.readUInt8()) << 14
            }
        }
        return length
    }

    private func decodeTight(_ r: VNCRect, stream: any ByteStream, fb: VNCFramebuffer) async throws {
        try fb.validate(r)
        let control = Int(try await stream.readUInt8())
        for i in 0..<4 where control & (1 << i) != 0 { tightStreams[i]?.reset() }
        let kind = control >> 4

        if kind == 0x08 { // Fill
            let color = try await stream.withBytes(3) { raw -> UInt32 in
                UInt32(raw[0]) << 16 | UInt32(raw[1]) << 8 | UInt32(raw[2]) | 0xFF00_0000
            }
            try fb.fill(r, color: color)
            return
        }
        if kind == 0x09 { // JPEG
            let length = try await Self.readCompactLength(stream)
            try await stream.withBytes(length) { jpeg in try Self.decodeJPEG(jpeg, rect: r, fb: fb) }
            return
        }
        guard kind <= 0x07 else { throw VNCError.malformed("Tight compression \(kind)") }

        let streamID = kind & 0x03
        var filter = 0
        if kind & 0x04 != 0 { filter = Int(try await stream.readUInt8()) }

        var palette: [UInt32] = []
        var dataSize = r.width * r.height * 3
        switch filter {
        case 0, 2: break // copy / gradient
        case 1:
            let count = Int(try await stream.readUInt8()) + 1
            palette = try await stream.withBytes(count * 3) { raw in
                (0..<count).map { i in UInt32(raw[i * 3]) << 16 | UInt32(raw[i * 3 + 1]) << 8 | UInt32(raw[i * 3 + 2]) | 0xFF00_0000 }
            }
            dataSize = count == 2 ? (r.width + 7) / 8 * r.height : r.width * r.height
        default:
            throw VNCError.malformed("Tight filter \(filter)")
        }

        let apply: (UnsafeRawBufferPointer) throws -> Void = { [self] data in
            guard data.count >= dataSize else { throw VNCError.malformed("Tight data truncated") }
            switch filter {
            case 1: try Self.applyTightPalette(palette, data: data, rect: r, fb: fb)
            case 2: applyTightGradient(data: data, rect: r, fb: fb)
            default: Self.applyTightCopy(data: data, rect: r, fb: fb)
            }
            fb.markDirty(r)
        }

        if dataSize < 12 {
            try await stream.withBytes(dataSize, apply)
        } else {
            let length = try await Self.readCompactLength(stream)
            let inflater = try tightStream(streamID)
            try await stream.withBytes(length) { compressed in
                try apply(try inflater.inflate(compressed, sizeHint: dataSize))
            }
        }
    }

    private static func applyTightCopy(data: UnsafeRawBufferPointer, rect r: VNCRect, fb: VNCFramebuffer) {
        var c = ByteCursor(data)
        for y in 0..<r.height {
            let row = fb.pixels + (r.y + y) * fb.width + r.x
            for x in 0..<r.width { row[x] = c.tpixelUnchecked() }
        }
    }

    private static func applyTightPalette(_ palette: [UInt32], data: UnsafeRawBufferPointer, rect r: VNCRect, fb: VNCFramebuffer) throws {
        let bytes = data.bindMemory(to: UInt8.self)
        if palette.count == 2 {
            let rowBytes = (r.width + 7) / 8
            for y in 0..<r.height {
                let row = fb.pixels + (r.y + y) * fb.width + r.x
                for x in 0..<r.width {
                    let bit = (bytes[y * rowBytes + x / 8] >> (7 - UInt8(x & 7))) & 1
                    row[x] = palette[Int(bit)]
                }
            }
        } else {
            for y in 0..<r.height {
                let row = fb.pixels + (r.y + y) * fb.width + r.x
                for x in 0..<r.width {
                    let index = Int(bytes[y * r.width + x])
                    guard index < palette.count else { throw VNCError.malformed("Tight palette index") }
                    row[x] = palette[index]
                }
            }
        }
    }

    /// Tight gradient filter: each component is predicted from left + up − up-left.
    private func applyTightGradient(data: UnsafeRawBufferPointer, rect r: VNCRect, fb: VNCFramebuffer) {
        let bytes = data.bindMemory(to: UInt8.self)
        let rowLength = r.width * 3
        if tightRowBuffer.count < rowLength * 2 { tightRowBuffer = [UInt8](repeating: 0, count: rowLength * 2) }
        tightRowBuffer.withUnsafeMutableBufferPointer { rows in
            guard let base = rows.baseAddress else { return }
            var previous = base, current = base + rowLength
            previous.update(repeating: 0, count: rowLength)
            for y in 0..<r.height {
                for x in 0..<r.width {
                    for c in 0..<3 {
                        let left = x > 0 ? Int(current[(x - 1) * 3 + c]) : 0
                        let up = Int(previous[x * 3 + c])
                        let upLeft = x > 0 ? Int(previous[(x - 1) * 3 + c]) : 0
                        let predicted = min(max(left + up - upLeft, 0), 255)
                        current[x * 3 + c] = UInt8(truncatingIfNeeded: predicted &+ Int(bytes[y * rowLength + x * 3 + c]))
                    }
                }
                let row = fb.pixels + (r.y + y) * fb.width + r.x
                for x in 0..<r.width {
                    row[x] = UInt32(current[x * 3]) << 16 | UInt32(current[x * 3 + 1]) << 8 | UInt32(current[x * 3 + 2]) | 0xFF00_0000
                }
                swap(&previous, &current)
            }
        }
    }

    /// Decodes a JPEG straight into the framebuffer region via ImageIO (hardware-accelerated on
    /// Apple silicon where available).
    static func decodeJPEG(_ jpeg: UnsafeRawBufferPointer, rect r: VNCRect, fb: VNCFramebuffer) throws {
        guard let base = jpeg.baseAddress, !jpeg.isEmpty else { throw VNCError.malformed("empty JPEG") }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: jpeg.count, deallocator: .none)
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              let context = CGContext(
                  data: fb.pixels + r.y * fb.width + r.x,
                  width: r.width,
                  height: r.height,
                  bitsPerComponent: 8,
                  bytesPerRow: fb.width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { throw VNCError.malformed("JPEG") }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
        fb.markDirty(r)
    }
}

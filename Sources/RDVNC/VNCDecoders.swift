import CZlib
import Foundation
import RDConnection

// MARK: - Zlib

/// A persistent zlib inflate stream (RFB Zlib/ZRLE keep one stream for the whole connection).
final class ZlibInflater {
    private let stream: UnsafeMutablePointer<z_stream>

    init() throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        let status = inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deallocate()
            throw VNCError.zlib(status)
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
    }

    /// Inflates all of `input` (which ends at a sync-flush point).
    func inflate(_ input: [UInt8], sizeHint: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: max(sizeHint, 1024))
        var produced = 0
        try input.withUnsafeBufferPointer { inBuf in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: inBuf.baseAddress)
            stream.pointee.avail_in = uInt(inBuf.count)
            repeat {
                if produced == output.count { output.append(contentsOf: [UInt8](repeating: 0, count: output.count)) }
                let status = output.withUnsafeMutableBufferPointer { outBuf -> Int32 in
                    stream.pointee.next_out = outBuf.baseAddress.map { $0 + produced }
                    stream.pointee.avail_out = uInt(outBuf.count - produced)
                    let s = CZlib.inflate(stream, Z_SYNC_FLUSH)
                    produced = outBuf.count - Int(stream.pointee.avail_out)
                    return s
                }
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw VNCError.zlib(status)
                }
                if status == Z_BUF_ERROR, stream.pointee.avail_in == 0 { break }
            } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        }
        stream.pointee.next_in = nil
        output.removeSubrange(produced...)
        return output
    }
}

// MARK: - Byte cursor

/// Bounds-checked sequential reader over decompressed data.
struct ByteCursor {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func u8() throws -> UInt8 {
        guard offset < bytes.count else { throw VNCError.malformed("compressed data truncated") }
        defer { offset += 1 }
        return bytes[offset]
    }

    /// ZRLE compressed pixel: 3 bytes B,G,R for our 32bpp/depth-24 format.
    mutating func cpixel() throws -> UInt32 {
        guard offset + 3 <= bytes.count else { throw VNCError.malformed("compressed data truncated") }
        defer { offset += 3 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | 0xFF00_0000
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

// MARK: - Decoders

/// Decodes rectangle payloads into the framebuffer. Owns per-connection decoder state
/// (zlib streams). Used only from the connection's receive task.
final class VNCDecoder {
    private var zlibStream: ZlibInflater?
    private var zrleStream: ZlibInflater?

    static let bytesPerPixel = 4

    func decode(_ encoding: VNCProtocol.Encoding, rect r: VNCRect, stream: any ByteStream, framebuffer fb: VNCFramebuffer) async throws {
        switch encoding {
        case .raw:
            try fb.validate(r)
            let length = r.width * r.height * Self.bytesPerPixel
            try await stream.withBytes(length) { try fb.write(r, from: $0) }

        case .copyRect:
            let sx = Int(try await stream.readUInt16())
            let sy = Int(try await stream.readUInt16())
            try fb.copy(from: sx, sy, to: r)

        case .rre:
            try fb.validate(r)
            let count = Int(try await stream.readUInt32())
            try fb.fill(r, color: try await readPixel(stream))
            for _ in 0..<count {
                let color = try await readPixel(stream)
                let sub = VNCRect(
                    x: r.x + Int(try await stream.readUInt16()),
                    y: r.y + Int(try await stream.readUInt16()),
                    width: Int(try await stream.readUInt16()),
                    height: Int(try await stream.readUInt16())
                )
                try fb.fill(sub, color: color)
            }

        case .hextile:
            try await decodeHextile(r, stream: stream, fb: fb)

        case .zlib:
            try fb.validate(r)
            let length = Int(try await stream.readUInt32())
            let compressed = try await stream.readBytes(length)
            if zlibStream == nil { zlibStream = try ZlibInflater() }
            guard let inflater = zlibStream else { return }
            let raw = try inflater.inflate(compressed, sizeHint: r.width * r.height * Self.bytesPerPixel)
            try raw.withUnsafeBytes { try fb.write(r, from: $0) }

        case .zrle:
            try fb.validate(r)
            let length = Int(try await stream.readUInt32())
            let compressed = try await stream.readBytes(length)
            if zrleStream == nil { zrleStream = try ZlibInflater() }
            guard let inflater = zrleStream else { return }
            let data = try inflater.inflate(compressed, sizeHint: r.width * r.height * 3 + 1024)
            try Self.decodeZRLE(r, data: data, fb: fb)

        case .desktopSize, .lastRect, .extendedDesktopSize:
            break // handled by the connection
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
                        let bytesPerSub = coloured ? 6 : 2
                        let fg = foreground
                        try await stream.withBytes(count * bytesPerSub) { raw in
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

    static func decodeZRLE(_ r: VNCRect, data: [UInt8], fb: VNCFramebuffer) throws {
        var c = ByteCursor(data)
        var palette = [UInt32](repeating: 0, count: 128)
        var ty = r.y
        while ty < r.y + r.height {
            let th = min(64, r.y + r.height - ty)
            var tx = r.x
            while tx < r.x + r.width {
                let tw = min(64, r.x + r.width - tx)
                let tile = VNCRect(x: tx, y: ty, width: tw, height: th)
                let sub = Int(try c.u8())
                switch sub {
                case 0: // raw CPIXELs
                    for y in 0..<th {
                        let row = fb.row(ty + y) + tx
                        for x in 0..<tw { row[x] = try c.cpixel() }
                    }
                    fb.markDirty(tile)
                case 1: // solid
                    try fb.fill(tile, color: try c.cpixel())
                case 2...16: // packed palette
                    for i in 0..<sub { palette[i] = try c.cpixel() }
                    let bits = sub == 2 ? 1 : (sub <= 4 ? 2 : 4)
                    let mask = (1 << bits) - 1
                    for y in 0..<th {
                        let row = fb.row(ty + y) + tx
                        var byte = 0, remaining = 0
                        for x in 0..<tw {
                            if remaining == 0 {
                                byte = Int(try c.u8())
                                remaining = 8
                            }
                            remaining -= bits
                            let index = (byte >> remaining) & mask
                            guard index < sub else { throw VNCError.malformed("ZRLE palette index") }
                            row[x] = palette[index]
                        }
                    }
                    fb.markDirty(tile)
                case 128: // plain RLE
                    try fillRuns(tile, fb: fb) { cursor in (try cursor.cpixel(), try cursor.runLength()) }(&c)
                case 130...255: // palette RLE
                    let size = sub - 128
                    for i in 0..<size { palette[i] = try c.cpixel() }
                    try fillRuns(tile, fb: fb) { cursor in
                        let index = Int(try cursor.u8())
                        guard index & 127 < size else { throw VNCError.malformed("ZRLE palette index") }
                        return (palette[index & 127], index & 128 != 0 ? try cursor.runLength() : 1)
                    }(&c)
                default:
                    throw VNCError.malformed("ZRLE subencoding \(sub)")
                }
                tx += 64
            }
            ty += 64
        }
    }

    /// Fills `tile` in raster order with runs produced by `next`.
    private static func fillRuns(
        _ tile: VNCRect,
        fb: VNCFramebuffer,
        _ next: @escaping (inout ByteCursor) throws -> (UInt32, Int)
    ) -> (inout ByteCursor) throws -> Void {
        { cursor in
            let total = tile.width * tile.height
            var position = 0
            while position < total {
                let (color, length) = try next(&cursor)
                guard length <= total - position else { throw VNCError.malformed("ZRLE run overflow") }
                for p in position..<(position + length) {
                    fb.row(tile.y + p / tile.width)[tile.x + p % tile.width] = color
                }
                position += length
            }
            fb.markDirty(tile)
        }
    }
}

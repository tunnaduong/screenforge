import CoreVideo
import Foundation

/// Generates deterministic synthetic frames (moving bars + checker regions) for tests, benchmarks
/// and the agent's `--test-pattern` mode. Buffers come from a reused pool.
public final class TestPatternGenerator: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let pixelFormat: OSType
    private let pool: CVPixelBufferPool

    /// - Parameter pixelFormat: `kCVPixelFormatType_32BGRA` or `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`.
    public init(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) throws {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        pool = try PixelBufferPools.makePool(width: width, height: height, pixelFormat: pixelFormat, minimumCount: 4)
    }

    /// Frame `index` of the animation. A white box moves horizontally across eight colour bars.
    public func frame(index: Int) throws -> CVPixelBuffer {
        let buffer = try PixelBufferPools.buffer(from: pool)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let boxSize = max(height / 6, 8)
        let boxX = (index * 8) % max(width - boxSize, 1)
        let boxY = height / 2 - boxSize / 2

        if pixelFormat == kCVPixelFormatType_32BGRA {
            fillBGRA(buffer, boxX: boxX, boxY: boxY, boxSize: boxSize)
        } else {
            fillYUV(buffer, boxX: boxX, boxY: boxY, boxSize: boxSize)
        }
        return buffer
    }

    // Eight colour bars (BGRA).
    static let bars: [(b: UInt8, g: UInt8, r: UInt8)] = [
        (255, 255, 255), (0, 255, 255), (255, 255, 0), (0, 255, 0),
        (255, 0, 255), (0, 0, 255), (255, 0, 0), (32, 32, 32),
    ]

    private func fillBGRA(_ buffer: CVPixelBuffer, boxX: Int, boxY: Int, boxSize: Int) {
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let barWidth = max(width / Self.bars.count, 1)
        // Build one row template per bar layout, then memcpy — fast enough for 4K at 60 fps.
        var row = [UInt8](repeating: 0, count: width * 4)
        for x in 0..<width {
            let c = Self.bars[min(x / barWidth, Self.bars.count - 1)]
            row[x * 4] = c.b; row[x * 4 + 1] = c.g; row[x * 4 + 2] = c.r; row[x * 4 + 3] = 255
        }
        row.withUnsafeBytes { src in
            guard let s = src.baseAddress else { return }
            for y in 0..<height { memcpy(base + y * stride, s, width * 4) }
        }
        for y in boxY..<min(boxY + boxSize, height) {
            memset(base + y * stride + boxX * 4, 0, boxSize * 4)
        }
    }

    private func fillYUV(_ buffer: CVPixelBuffer, boxX: Int, boxY: Int, boxSize: Int) {
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let barWidth = max(width / Self.bars.count, 1)
        var yRow = [UInt8](repeating: 0, count: width)
        var cRow = [UInt8](repeating: 0, count: width) // interleaved CbCr at half horizontal res
        for x in 0..<width {
            let c = Self.bars[min(x / barWidth, Self.bars.count - 1)]
            let (yv, cb, cr) = Self.rgbToYCbCr709Full(r: c.r, g: c.g, b: c.b)
            yRow[x] = yv
            if x % 2 == 0 { cRow[x] = cb; cRow[x + 1 < width ? x + 1 : x] = cr }
        }
        yRow.withUnsafeBytes { src in
            guard let s = src.baseAddress else { return }
            for y in 0..<height { memcpy(yBase + y * yStride, s, width) }
        }
        cRow.withUnsafeBytes { src in
            guard let s = src.baseAddress else { return }
            for y in 0..<(height + 1) / 2 { memcpy(cBase + y * cStride, s, min(width, cStride)) }
        }
        let (by, bcb, bcr) = Self.rgbToYCbCr709Full(r: 0, g: 0, b: 0)
        for y in boxY..<min(boxY + boxSize, height) {
            memset(yBase + y * yStride + boxX, Int32(by), boxSize)
        }
        for y in (boxY / 2)..<min((boxY + boxSize) / 2, (height + 1) / 2) {
            var x = boxX & ~1
            while x < min(boxX + boxSize, width - 1) {
                cBase[y * cStride + x] = bcb
                cBase[y * cStride + x + 1] = bcr
                x += 2
            }
        }
    }

    /// BT.709 full-range RGB → Y'CbCr.
    public static func rgbToYCbCr709Full(r: UInt8, g: UInt8, b: UInt8) -> (UInt8, UInt8, UInt8) {
        let rf = Double(r) / 255, gf = Double(g) / 255, bf = Double(b) / 255
        let y = 0.2126 * rf + 0.7152 * gf + 0.0722 * bf
        let cb = (bf - y) / 1.8556 + 0.5
        let cr = (rf - y) / 1.5748 + 0.5
        func clamp(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }
        return (clamp(y), clamp(cb), clamp(cr))
    }
}

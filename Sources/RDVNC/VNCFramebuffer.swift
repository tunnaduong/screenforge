import CoreVideo
import Foundation
import RDCore

struct VNCRect: Equatable, Sendable {
    var x: Int, y: Int, width: Int, height: Int

    var isEmpty: Bool { width <= 0 || height <= 0 }

    func union(_ o: VNCRect) -> VNCRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let minX = min(x, o.x), minY = min(y, o.y)
        let maxX = max(x + width, o.x + o.width), maxY = max(y + height, o.y + o.height)
        return VNCRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// The remote desktop image.
///
/// Decoders write into `pixels` (CPU memory, 32-bit BGRX — the RFB wire format we request). On
/// `publish()`, only the regions that changed are copied into the next of several IOSurface-backed
/// `CVPixelBuffer`s, which the renderer samples directly as Metal textures (zero-copy on Apple
/// silicon's unified memory). Rotating buffers means the CPU never writes a surface the GPU may
/// still be reading.
final class VNCFramebuffer {
    static let displayBufferCount = 3
    /// Above this many dirty rects per buffer, collapse to the bounding box.
    static let maxTrackedRects = 48

    private(set) var width: Int
    private(set) var height: Int
    private(set) var pixels: UnsafeMutablePointer<UInt32>

    private var pool: CVPixelBufferPool
    private var displayBuffers: [CVPixelBuffer] = []
    /// Regions each display buffer is missing relative to `pixels`.
    private var stale: [[VNCRect]]
    private var updateDirty: [VNCRect] = []
    private var nextBuffer = 0

    init(width: Int, height: Int) throws {
        self.width = width
        self.height = height
        pixels = .allocate(capacity: width * height)
        pixels.initialize(repeating: 0xFF20_2020, count: width * height)
        pool = try Self.makePool(width: width, height: height)
        stale = Array(repeating: [VNCRect(x: 0, y: 0, width: width, height: height)], count: Self.displayBufferCount)
        for _ in 0..<Self.displayBufferCount {
            displayBuffers.append(try Self.makeBuffer(pool))
        }
    }

    deinit {
        pixels.deallocate()
    }

    func resize(width: Int, height: Int) throws {
        guard width != self.width || height != self.height else { return }
        let newPixels = UnsafeMutablePointer<UInt32>.allocate(capacity: width * height)
        newPixels.initialize(repeating: 0xFF20_2020, count: width * height)
        // Preserve the overlapping region so a resize doesn't flash.
        let copyW = min(width, self.width), copyH = min(height, self.height)
        for y in 0..<copyH {
            (newPixels + y * width).update(from: pixels + y * self.width, count: copyW)
        }
        pixels.deallocate()
        pixels = newPixels
        self.width = width
        self.height = height
        pool = try Self.makePool(width: width, height: height)
        displayBuffers = try (0..<Self.displayBufferCount).map { _ in try Self.makeBuffer(pool) }
        stale = Array(repeating: [VNCRect(x: 0, y: 0, width: width, height: height)], count: Self.displayBufferCount)
        updateDirty = []
    }

    // MARK: Writing (all bounds-checked)

    func contains(_ r: VNCRect) -> Bool {
        r.x >= 0 && r.y >= 0 && r.width >= 0 && r.height >= 0 && r.x + r.width <= width && r.y + r.height <= height
    }

    func validate(_ r: VNCRect) throws {
        guard contains(r) else { throw VNCError.rectangleOutOfBounds }
    }

    func markDirty(_ r: VNCRect) {
        guard !r.isEmpty else { return }
        updateDirty.append(r)
    }

    func fill(_ r: VNCRect, color: UInt32) throws {
        try validate(r)
        for y in r.y..<(r.y + r.height) {
            (pixels + y * width + r.x).update(repeating: color, count: r.width)
        }
        markDirty(r)
    }

    /// Copies packed 32-bit pixels (`r.width` per row) from `source`.
    func write(_ r: VNCRect, from source: UnsafeRawBufferPointer) throws {
        try validate(r)
        guard source.count >= r.width * r.height * 4, let base = source.baseAddress else { throw VNCError.malformed("pixel data") }
        for row in 0..<r.height {
            memcpy(pixels + (r.y + row) * width + r.x, base + row * r.width * 4, r.width * 4)
        }
        markDirty(r)
    }

    func copy(from sx: Int, _ sy: Int, to dst: VNCRect) throws {
        try validate(dst)
        try validate(VNCRect(x: sx, y: sy, width: dst.width, height: dst.height))
        // Choose row order so overlapping regions are copied correctly.
        let rows: [Int] = sy < dst.y ? Array((0..<dst.height).reversed()) : Array(0..<dst.height)
        for row in rows {
            memmove(pixels + (dst.y + row) * width + dst.x, pixels + (sy + row) * width + sx, dst.width * 4)
        }
        markDirty(dst)
    }

    /// Direct row pointer for decoders that write pixel-by-pixel. Caller must have validated.
    @inline(__always)
    func row(_ y: Int) -> UnsafeMutablePointer<UInt32> { pixels + y * width }

    // MARK: Publishing

    var hasPendingChanges: Bool { !updateDirty.isEmpty }

    /// Brings the next display buffer up to date and returns it, or nil if nothing changed.
    func publish() -> CVPixelBuffer? {
        guard !updateDirty.isEmpty else { return nil }
        for i in 0..<stale.count {
            stale[i].append(contentsOf: updateDirty)
            if stale[i].count > Self.maxTrackedRects {
                stale[i] = [stale[i].reduce(VNCRect(x: 0, y: 0, width: 0, height: 0)) { $0.union($1) }]
            }
        }
        updateDirty.removeAll(keepingCapacity: true)

        let index = nextBuffer
        nextBuffer = (nextBuffer + 1) % displayBuffers.count
        let buffer = displayBuffers[index]
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for r in stale[index] where contains(r) {
            for y in r.y..<(r.y + r.height) {
                memcpy(base + y * stride + r.x * 4, pixels + y * width + r.x, r.width * 4)
            }
        }
        stale[index].removeAll(keepingCapacity: true)
        return buffer
    }

    // MARK: CoreVideo

    private static func makePool(width: Int, height: Int) throws -> CVPixelBufferPool {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw VNCError.malformed("pixel buffer pool (\(status))") }
        return pool
    }

    private static func makeBuffer(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw VNCError.malformed("pixel buffer (\(status))") }
        return buffer
    }
}

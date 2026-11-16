import CoreVideo
import Metal
@testable import RDRendering
import XCTest

final class ViewportLayoutTests: XCTestCase {
    func testFitLetterboxes() {
        let layout = ViewportLayout(contentSize: CGSize(width: 1920, height: 1080), drawableSize: CGSize(width: 1000, height: 1000), mode: .fit)
        XCTAssertEqual(layout.scale, 1000.0 / 1920.0, accuracy: 1e-9)
        let r = layout.contentRect
        XCTAssertEqual(r.width, 1000, accuracy: 1e-6)
        XCTAssertEqual(r.minY, (1000 - 562.5) / 2, accuracy: 1e-6)
    }

    func testFillCrops() {
        let layout = ViewportLayout(contentSize: CGSize(width: 1920, height: 1080), drawableSize: CGSize(width: 1000, height: 1000), mode: .fill)
        XCTAssertEqual(layout.contentRect.height, 1000, accuracy: 1e-6)
        XCTAssertGreaterThan(layout.contentRect.width, 1000)
    }

    func testNativeIsOneToOne() {
        let layout = ViewportLayout(contentSize: CGSize(width: 800, height: 600), drawableSize: CGSize(width: 1000, height: 1000), mode: .native)
        XCTAssertEqual(layout.contentRect, CGRect(x: 100, y: 200, width: 800, height: 600))
    }

    func testNormalizedRoundTripAndClamping() {
        let layout = ViewportLayout(contentSize: CGSize(width: 1920, height: 1080), drawableSize: CGSize(width: 1280, height: 900), mode: .fit, zoom: 2, pan: CGPoint(x: 100, y: -40))
        let p = CGPoint(x: 0.3, y: 0.7)
        let back = layout.normalizedPoint(fromDrawable: layout.drawablePoint(fromNormalized: p))
        XCTAssertEqual(back.x, p.x, accuracy: 1e-9)
        XCTAssertEqual(back.y, p.y, accuracy: 1e-9)
        XCTAssertEqual(layout.normalizedPoint(fromDrawable: CGPoint(x: -5000, y: 99_999)), CGPoint(x: 0, y: 1))
    }

    func testPanIsClampedSoContentCoversViewport() {
        let layout = ViewportLayout(contentSize: CGSize(width: 1000, height: 1000), drawableSize: CGSize(width: 1000, height: 1000), mode: .fit, zoom: 2, pan: CGPoint(x: 5000, y: 0))
        XCTAssertEqual(layout.contentRect.minX, 0, accuracy: 1e-6)
        XCTAssertTrue(layout.prefersBicubic)
    }

    func testNDCRectCoversFullViewportWhenSizesMatch() {
        let layout = ViewportLayout(contentSize: CGSize(width: 100, height: 50), drawableSize: CGSize(width: 100, height: 50), mode: .fit)
        XCTAssertEqual(layout.ndcRect, SIMD4<Float>(-1, -1, 1, 1))
    }
}

final class MetalRendererTests: XCTestCase {
    private func bgraBuffer(width: Int, height: Int, b: UInt8, g: UInt8, r: UInt8) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer), kCVReturnSuccess)
        let pb = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            for x in 0..<width {
                let o = y * stride + x * 4
                base[o] = b; base[o + 1] = g; base[o + 2] = r; base[o + 3] = 0
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    func testRendersBGRAFrameWithLetterbox() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try MetalRenderer()
        renderer.setCursor(nil) // the default pointer would sit on the centre pixel checked below
        let frame = RenderFrame(pixelBuffer: try bgraBuffer(width: 64, height: 32, b: 0, g: 0, r: 255), frameID: 1)
        let (texture, gpuMs) = try renderer.renderOffscreen(frame: frame, size: CGSize(width: 64, height: 64))
        XCTAssertGreaterThanOrEqual(gpuMs, 0)

        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            var p = [UInt8](repeating: 0, count: 4)
            texture.getBytes(&p, bytesPerRow: 64 * 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return p
        }
        XCTAssertEqual(pixel(32, 32), [0, 0, 255, 255], "centre is the red frame (BGRA)")
        XCTAssertNotEqual(pixel(32, 2), [0, 0, 255, 255], "top is letterbox in Fit mode")
    }

    func testFrameBufferKeepsNewestAndCountsSkips() throws {
        let fb = FrameBuffer()
        let a = RenderFrame(pixelBuffer: try bgraBuffer(width: 2, height: 2, b: 0, g: 0, r: 0), frameID: 1)
        let b = RenderFrame(pixelBuffer: try bgraBuffer(width: 2, height: 2, b: 0, g: 0, r: 0), frameID: 2)
        fb.push(a)
        fb.push(b)
        XCTAssertEqual(fb.consume()?.frame.frameID, 2)
        XCTAssertEqual(fb.skippedFrames, 1)
        XCTAssertEqual(fb.consume()?.isNew, false)
    }
}

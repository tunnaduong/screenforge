import CoreVideo
import Metal
@testable import RDRendering
import XCTest

final class ViewportLayoutTests: XCTestCase {
    func testObscuredBottomLetsZoomedImageReachTheBarsEdge() {
        // 1000×2000 view, bottom half covered by bars and keyboard, zoomed 2×.
        let layout = ViewportLayout(
            contentSize: CGSize(width: 1000, height: 1000),
            drawableSize: CGSize(width: 1000, height: 2000),
            mode: .fit,
            zoom: 2,
            pan: CGPoint(x: 0, y: -10000),
            obscuredBottom: 1000
        )
        XCTAssertEqual(layout.visibleRect, CGRect(x: 0, y: 0, width: 1000, height: 1000))
        // Dragged all the way up: the image's bottom edge sits exactly at the top of the bars.
        XCTAssertEqual(layout.contentRect.maxY, 1000, accuracy: 1e-6)
        // Not zoomed: the whole image fits in the uncovered part.
        let fit = ViewportLayout(
            contentSize: CGSize(width: 1000, height: 1000),
            drawableSize: CGSize(width: 1000, height: 2000),
            mode: .fit,
            obscuredBottom: 1000
        )
        XCTAssertEqual(fit.contentRect, CGRect(x: 0, y: 0, width: 1000, height: 1000))
    }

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

    /// Decoded H.264/HEVC frames are 4:2:0 full-range Y'CbCr; the shader converts them to RGB (BT.709).
    func testRendersYCbCrVideoFrameAsCorrectColour() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let width = 64, height = 32
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &buffer), kCVReturnSuccess)
        let pb = try XCTUnwrap(buffer)
        // Pure red in BT.709 full range: Y=54, Cb=98, Cr=255.
        CVPixelBufferLockBaseAddress(pb, [])
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 1)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<height { memset(luma + y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0), 54, width) }
        for y in 0..<height / 2 {
            let row = chroma + y * CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for x in stride(from: 0, to: width, by: 2) { row[x] = 98; row[x + 1] = 255 }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let renderer = try MetalRenderer()
        renderer.setCursor(nil)
        let (texture, _) = try renderer.renderOffscreen(frame: RenderFrame(pixelBuffer: pb, frameID: 1), size: CGSize(width: width, height: height))
        var pixel = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&pixel, bytesPerRow: width * 4, from: MTLRegionMake2D(32, 16, 1, 1), mipmapLevel: 0)
        // BGRA
        XCTAssertLessThanOrEqual(pixel[0], 3)
        XCTAssertLessThanOrEqual(pixel[1], 3)
        XCTAssertGreaterThanOrEqual(pixel[2], 252)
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

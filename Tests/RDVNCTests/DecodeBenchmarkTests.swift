import CoreGraphics
import Foundation
import ImageIO
import RDCore
@testable import RDVNC
import UniformTypeIdentifiers
import XCTest

/// Full-frame 1920×1080 decode timings. Printed for tracking; asserted against generous budgets
/// so a regression (e.g. losing optimization of the hot path) fails loudly.
final class DecodeBenchmarkTests: XCTestCase {
    let width = 1920
    let height = 1080

    /// Screen-like ZRLE content: ~60% UI (solid / palette-RLE), ~40% photo-like raw tiles.
    private func makeZRLEFrame() -> [UInt8] {
        var data: [UInt8] = []
        var seed: UInt32 = 12345
        func rnd() -> UInt8 {
            seed = seed &* 1_103_515_245 &+ 12345
            return UInt8(truncatingIfNeeded: seed >> 16)
        }
        for ty in stride(from: 0, to: height, by: 64) {
            for tx in stride(from: 0, to: width, by: 64) {
                let tw = min(64, width - tx), th = min(64, height - ty)
                switch (tx / 64 + ty / 64) % 5 {
                case 0, 1: // raw (photo/video)
                    data.append(0)
                    for _ in 0..<(tw * th) { data += [rnd(), rnd(), rnd()] }
                case 2: // solid
                    data += [1, 240, 240, 240]
                default: // palette RLE (text on background)
                    data += [UInt8(128 + 3), 255, 255, 255, 0, 0, 0, 30, 120, 220]
                    var left = tw * th
                    while left > 0 {
                        let run = min(left, Int(rnd() % 40) + 1)
                        data.append(0x80 | (rnd() % 3))
                        var r = run - 1
                        while r >= 255 { data.append(255); r -= 255 }
                        data.append(UInt8(r))
                        left -= run
                    }
                }
            }
        }
        return data
    }

    func testZRLEFullFrame() throws {
        let fb = try VNCFramebuffer(width: width, height: height)
        let deflater = Deflater()
        let inflater = try ZlibInflater()
        let rect = VNCRect(x: 0, y: 0, width: width, height: height)
        var times: [Double] = []
        for _ in 0..<5 {
            let compressed = deflater.compress(makeZRLEFrame())
            let start = MonotonicClock.nowNanos()
            try compressed.withUnsafeBytes { raw in
                let data = try inflater.inflate(raw, sizeHint: width * height * 3)
                try VNCDecoder.decodeZRLE(rect, data: data, fb: fb)
            }
            _ = fb.publish()
            times.append(MonotonicClock.millis(since: start))
        }
        let best = times.min() ?? 0
        print(String(format: "ZRLE 1920×1080 full frame (inflate+decode+publish): best %.2f ms", best))
        XCTAssertLessThan(best, 60, "full-frame ZRLE decode is far too slow — is the hot path optimized?")
    }

    func testTightJPEGFullFrame() throws {
        // Encode a gradient as JPEG with ImageIO.
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue))
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                                colors: [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)] as CFArray,
                                                locations: nil))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        let image = try XCTUnwrap(context.makeImage())
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let fb = try VNCFramebuffer(width: width, height: height)
        var times: [Double] = []
        for _ in 0..<5 {
            let start = MonotonicClock.nowNanos()
            try (jpeg as Data).withUnsafeBytes { try VNCDecoder.decodeJPEG($0, rect: VNCRect(x: 0, y: 0, width: width, height: height), fb: fb) }
            times.append(MonotonicClock.millis(since: start))
        }
        // Top-left should be red-ish, bottom-right blue-ish (BGRX in memory).
        let topLeft = fb.pixels[0], bottomRight = fb.pixels[width * height - 1]
        XCTAssertGreaterThan((topLeft >> 16) & 0xFF, 150)
        XCTAssertGreaterThan(bottomRight & 0xFF, 150)
        let best = times.min() ?? 0
        print(String(format: "Tight JPEG 1920×1080 (%d KB): best %.2f ms", jpeg.length / 1024, best))
        XCTAssertLessThan(best, 60)
    }
}

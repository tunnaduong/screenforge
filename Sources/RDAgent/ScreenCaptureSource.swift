import RDInput
#if os(macOS)
import AppKit
import CoreMedia
import Foundation
import os
import RDCore
import RDProtocol
import ScreenCaptureKit

public enum CaptureError: Error, LocalizedError {
    case permissionDenied
    case displayNotFound(UInt32)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Screen Recording permission is required. Enable it in System Settings → Privacy & Security → Screen & System Audio Recording."
        case let .displayNotFound(id): "Display \(id) not found."
        }
    }
}

/// ScreenCaptureKit-based display capture.
///
/// Frames arrive as IOSurface-backed 4:2:0 full-range buffers scaled on the GPU by the window
/// server to the requested size — they go straight into the hardware encoder with no CPU copy.
public final class ScreenCaptureSource: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "\(Brand.bundleIdentifierPrefix).capture", qos: .userInteractive)
    private let log = Log("capture")
    private var stream: SCStream?
    private var handler: CapturedFrameHandler?
    private var onFailure: (@Sendable (any Error) -> Void)?
    private var currentDisplayID: UInt32 = 0

    override public init() {
        super.init()
    }

    public func setOnFailure(_ handler: @escaping @Sendable (any Error) -> Void) {
        onFailure = handler
    }

    public func displays() async throws -> [DisplayInfo] {
        let content = try await shareableContent()
        let names = await MainActor.run { Self.screenNames() }
        let mainID = CGMainDisplayID()
        return content.displays.map { display in
            let mode = CGDisplayCopyDisplayMode(display.displayID)
            let pixelWidth = mode?.pixelWidth ?? display.width
            let pixelHeight = mode?.pixelHeight ?? display.height
            let bounds = CGDisplayBounds(display.displayID)
            return DisplayInfo(
                id: display.displayID,
                name: names[display.displayID] ?? "Display \(display.displayID)",
                pixelWidth: UInt32(pixelWidth),
                pixelHeight: UInt32(pixelHeight),
                scale: Float(pixelWidth) / Float(max(display.width, 1)),
                originX: Int32(bounds.origin.x),
                originY: Int32(bounds.origin.y),
                isMain: display.displayID == mainID
            )
        }
    }

    @MainActor
    private static func screenNames() -> [UInt32: String] {
        var names: [UInt32: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[number.uint32Value] = screen.localizedName
            }
        }
        return names
    }

    private func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            if !CGPreflightScreenCaptureAccess() { throw CaptureError.permissionDenied }
            throw error
        }
    }

    public func start(configuration: CaptureConfiguration, handler: @escaping CapturedFrameHandler) async throws {
        let content = try await shareableContent()
        guard let display = content.displays.first(where: { $0.displayID == configuration.displayID }) else {
            throw CaptureError.displayNotFound(configuration.displayID)
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: Self.streamConfiguration(configuration), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync { self.handler = handler }
        try await stream.startCapture()
        self.stream = stream
        currentDisplayID = configuration.displayID
        log.info("Capture started: display \(configuration.displayID) → \(configuration.width)x\(configuration.height) @\(configuration.frameRate)fps")
    }

    public func update(configuration: CaptureConfiguration) async throws {
        guard let stream else { return }
        if configuration.displayID != currentDisplayID {
            let content = try await shareableContent()
            guard let display = content.displays.first(where: { $0.displayID == configuration.displayID }) else {
                throw CaptureError.displayNotFound(configuration.displayID)
            }
            try await stream.updateContentFilter(SCContentFilter(display: display, excludingWindows: []))
            currentDisplayID = configuration.displayID
        }
        try await stream.updateConfiguration(Self.streamConfiguration(configuration))
        log.info("Capture updated: display \(configuration.displayID) → \(configuration.width)x\(configuration.height) @\(configuration.frameRate)fps")
    }

    public func stop() async {
        queue.sync { handler = nil }
        guard let stream else { return }
        self.stream = nil
        do {
            try await stream.stopCapture()
        } catch {
            log.debug("stopCapture: \(error.localizedDescription)")
        }
    }

    static func streamConfiguration(_ c: CaptureConfiguration) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = c.width
        config.height = c.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(c.frameRate, 1)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 4
        config.showsCursor = c.showsCursor
        config.capturesAudio = false
        return config
    }

    // MARK: SCStreamOutput

    public func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let handler else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus),
              status == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return } // idle/blank frames carry no new pixels
        handler(pixelBuffer, MonotonicClock.nowNanos())
    }

    // MARK: SCStreamDelegate

    public func stream(_: SCStream, didStopWithError error: any Error) {
        log.error("Capture stopped: \(error.localizedDescription)")
        onFailure?(error)
    }
}
#endif

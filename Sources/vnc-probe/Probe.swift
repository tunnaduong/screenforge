// vnc-probe — connects to a VNC server with the ScreenForge engine, measures throughput and
// optionally saves a screenshot. Used for real-server verification and benchmarking.
//
//   swift run vnc-probe vnc://user@host[:port] [--seconds 10] [--png out.png] [--metal]
//   Password: --password-env NAME (reads $NAME) or interactive prompt. Never pass it as an argument.

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import RDConnection
import RDCore
import RDRendering
import RDVNC
import UniformTypeIdentifiers

final class ProbeSink: FrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    private var _last: CVPixelBuffer?
    private var _first: UInt64?

    func present(_ pixelBuffer: CVPixelBuffer, frameID _: UInt64) {
        lock.withLock {
            _count += 1
            _last = pixelBuffer
            if _first == nil { _first = MonotonicClock.nowNanos() }
        }
    }

    var count: Int { lock.withLock { _count } }
    var last: CVPixelBuffer? { lock.withLock { _last } }
    var firstFrameAt: UInt64? { lock.withLock { _first } }
}

func savePNG(_ buffer: CVPixelBuffer, to path: String) throws {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer),
          let context = CGContext(
              data: base,
              width: CVPixelBufferGetWidth(buffer),
              height: CVPixelBufferGetHeight(buffer),
              bitsPerComponent: 8,
              bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
              space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
          ),
          let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw ConnectionError.protocolError("could not encode PNG") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw ConnectionError.protocolError("could not write PNG") }
}

func readPassword(prompt: String) -> String? {
    guard isatty(STDIN_FILENO) != 0 else { return readLine() }
    return getpass(prompt).map { String(cString: $0) }
}

@main
struct Probe {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            defer { args.removeSubrange(i...(i + 1)) }
            return args[i + 1]
        }
        let seconds = Double(option("--seconds") ?? "10") ?? 10
        let png = option("--png")
        let passwordEnv = option("--password-env")
        let useMetal = args.contains("--metal")
        args.removeAll { $0 == "--metal" }
        if args.contains("--verbose") { LogConfiguration.minimumLevel = .debug }
        args.removeAll { $0 == "--verbose" }
        LogConfiguration.mirrorToStderr = true

        guard let target = args.first else {
            print("usage: vnc-probe vnc://[user@]host[:port] [--seconds N] [--png file] [--password-env VAR] [--metal] [--verbose]")
            exit(2)
        }
        let url: ConnectionURL
        do { url = try ConnectionURL.parse(target) } catch {
            print("error: \(error.localizedDescription)")
            exit(2)
        }

        var credentials = ConnectionCredentials(username: url.username, password: url.transientPassword)
        if let env = passwordEnv { credentials.password = ProcessInfo.processInfo.environment[env] }

        let sink = ProbeSink()
        var connection = VNCConnection(url: url, credentials: credentials, frameSink: sink)
        let start = MonotonicClock.nowNanos()
        do {
            try await connection.connect()
        } catch ConnectionError.credentialsRequired(let requirement) {
            print("Server requires \(requirement == .usernameAndPassword ? "a user name and password" : "a password").")
            if requirement == .usernameAndPassword, credentials.username == nil {
                print("Re-run with vnc://USER@\(url.host)")
                exit(3)
            }
            credentials.password = readPassword(prompt: "Password: ")
            connection = VNCConnection(url: url, credentials: credentials, frameSink: sink)
            do { try await connection.connect() } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }

        let connected = MonotonicClock.millis(since: start)
        let info = connection.serverInfo
        print("Connected in \(Int(connected)) ms: “\(info?.name ?? "")” \(info?.width ?? 0)×\(info?.height ?? 0), \(info?.protocolVersion ?? ""), security \(info?.securityType.rawValue ?? 0)")

        let eventTask = Task {
            for await event in connection.events {
                if case let .disconnected(error) = event {
                    print("Disconnected: \(error?.localizedDescription ?? "by user")")
                }
            }
        }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let stats = connection.stats
        let firstFrameMs = sink.firstFrameAt.map { Double($0 - start) / 1_000_000 }
        print(String(format: "Frames: %d in %.1fs (%.1f updates/s) · first frame %.0f ms · %.2f MB received (%.2f Mbps)",
                     sink.count, seconds, Double(sink.count) / seconds, firstFrameMs ?? -1,
                     Double(stats.bytesReceived) / 1_048_576, Double(stats.bytesReceived) * 8 / seconds / 1_000_000))
        print(String(format: "Per update: decode %.2f ms (CPU) · network wait %.2f ms · input→update %.0f ms",
                     stats.decodeMs ?? 0, stats.networkMs ?? 0, stats.inputToUpdateMs ?? -1))
        print("Encodings used: " + stats.encodingHistogram.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: ", "))

        if useMetal, let last = sink.last {
            do {
                let renderer = try MetalRenderer()
                let frame = RenderFrame(pixelBuffer: last, frameID: 1)
                var gpu: [Double] = []
                for _ in 0..<60 {
                    let (_, ms) = try renderer.renderOffscreen(frame: frame, size: CGSize(width: 2560, height: 1600))
                    gpu.append(ms)
                }
                gpu.sort()
                print(String(format: "Metal render (to 2560×1600): median %.3f ms, p95 %.3f ms", gpu[gpu.count / 2], gpu[Int(Double(gpu.count) * 0.95)]))
            } catch {
                print("Metal benchmark failed: \(error.localizedDescription)")
            }
        }
        if let png, let last = sink.last {
            do {
                try savePNG(last, to: png)
                print("Saved \(png)")
            } catch {
                print("PNG failed: \(error.localizedDescription)")
            }
        }
        connection.disconnect()
        eventTask.cancel()
    }
}

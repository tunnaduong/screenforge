import Combine
import Foundation
import RDCore
import RDProtocol
import RDRendering

/// App-wide preferences, persisted in `UserDefaults`.
@MainActor
public final class ClientSettings: ObservableObject {
    private let defaults: UserDefaults

    @Published public var clipboardSync: Bool { didSet { defaults.set(clipboardSync, forKey: Keys.clipboardSync) } }
    @Published public var showPerformanceHUD: Bool { didSet { defaults.set(showPerformanceHUD, forKey: Keys.hud) } }
    @Published public var defaultScalingMode: ScalingMode { didSet { defaults.set(defaultScalingMode.rawValue, forKey: Keys.scaling) } }
    @Published public var preferredCodec: VideoCodec { didSet { defaults.set(Int(preferredCodec.rawValue), forKey: Keys.codec) } }
    @Published public var maxFrameRate: Int { didSet { defaults.set(maxFrameRate, forKey: Keys.fps) } }
    @Published public var autoReconnect: Bool { didSet { defaults.set(autoReconnect, forKey: Keys.reconnect) } }
    /// When false, ⌘Q / ⌘W / ⌘H / ⌘M / ⌘, stay with this app instead of going to the remote.
    @Published public var forwardAppShortcuts: Bool { didSet { defaults.set(forwardAppShortcuts, forKey: Keys.forwardShortcuts) } }
    @Published public var autoHideToolbar: Bool { didSet { defaults.set(autoHideToolbar, forKey: Keys.autoHide) } }
    @Published public var verboseLogging: Bool {
        didSet {
            defaults.set(verboseLogging, forKey: Keys.verbose)
            LogConfiguration.minimumLevel = verboseLogging ? .debug : .info
        }
    }

    enum Keys {
        static let clipboardSync = "clipboardSync"
        static let hud = "showPerformanceHUD"
        static let scaling = "defaultScalingMode"
        static let codec = "preferredCodec"
        static let fps = "maxFrameRate"
        static let reconnect = "autoReconnect"
        static let forwardShortcuts = "forwardAppShortcuts"
        static let autoHide = "autoHideToolbar"
        static let verbose = "verboseLogging"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.clipboardSync: true,
            Keys.hud: false,
            Keys.scaling: ScalingMode.fit.rawValue,
            Keys.codec: Int(VideoCodec.hevc.rawValue),
            Keys.fps: 60,
            Keys.reconnect: true,
            Keys.forwardShortcuts: false,
            Keys.autoHide: true,
            Keys.verbose: false,
        ])
        clipboardSync = defaults.bool(forKey: Keys.clipboardSync)
        showPerformanceHUD = defaults.bool(forKey: Keys.hud)
        defaultScalingMode = ScalingMode(rawValue: defaults.string(forKey: Keys.scaling) ?? "") ?? .fit
        preferredCodec = VideoCodec(rawValue: UInt8(clamping: defaults.integer(forKey: Keys.codec))) ?? .hevc
        maxFrameRate = defaults.integer(forKey: Keys.fps)
        autoReconnect = defaults.bool(forKey: Keys.reconnect)
        forwardAppShortcuts = defaults.bool(forKey: Keys.forwardShortcuts)
        autoHideToolbar = defaults.bool(forKey: Keys.autoHide)
        verboseLogging = defaults.bool(forKey: Keys.verbose)
        LogConfiguration.minimumLevel = verboseLogging ? .debug : .info
    }

    /// Codec preference list sent to the agent: preferred first, then the other hardware codecs.
    public func codecPreference(override: VideoCodec? = nil) -> [VideoCodec] {
        let supported = CodecFactory.supportedDecodeCodecs().filter { $0 != .raw }
        let first = override ?? preferredCodec
        return ([first] + supported).reduce(into: [VideoCodec]()) { result, codec in
            if supported.contains(codec), !result.contains(codec) { result.append(codec) }
        }
    }
}

import RDCodec

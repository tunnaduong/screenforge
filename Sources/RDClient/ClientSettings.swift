import Combine
import Foundation
import RDCore
import RDRendering

public enum TouchInputMode: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Tap where you want to click.
    case touch
    /// The screen is a trackpad that moves a cursor.
    case trackpad

    public var id: String { rawValue }
    public var title: String { self == .touch ? "Touch" : "Trackpad" }
    public var symbolName: String { self == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left" }
}

/// Trade-off between picture quality and smoothness (Tight JPEG quality / zlib effort).
public enum PictureQuality: String, CaseIterable, Codable, Sendable, Identifiable {
    case high, balanced, fast

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .high: "High"
        case .balanced: "Balanced"
        case .fast: "Fast (low bandwidth)"
        }
    }

    public var jpegQuality: Int { self == .high ? 9 : self == .balanced ? 7 : 4 }
    public var compressLevel: Int { self == .fast ? 6 : 1 }
}

/// App-wide preferences, persisted in `UserDefaults`.
@MainActor
public final class ClientSettings: ObservableObject {
    private let defaults: UserDefaults

    @Published public var clipboardSync: Bool { didSet { defaults.set(clipboardSync, forKey: "clipboardSync") } }
    @Published public var autoReconnect: Bool { didSet { defaults.set(autoReconnect, forKey: "autoReconnect") } }
    @Published public var showPerformanceHUD: Bool { didSet { defaults.set(showPerformanceHUD, forKey: "showPerformanceHUD") } }
    @Published public var defaultScalingMode: ScalingMode { didSet { defaults.set(defaultScalingMode.rawValue, forKey: "defaultScalingMode") } }
    @Published public var touchInputMode: TouchInputMode { didSet { defaults.set(touchInputMode.rawValue, forKey: "touchInputMode") } }
    /// When false, ⌘Q / ⌘W / ⌘H / ⌘M / ⌘, stay with this app instead of going to the remote.
    @Published public var forwardAppShortcuts: Bool { didSet { defaults.set(forwardAppShortcuts, forKey: "forwardAppShortcuts") } }
    @Published public var autoHideToolbar: Bool { didSet { defaults.set(autoHideToolbar, forKey: "autoHideToolbar") } }
    @Published public var pictureQuality: PictureQuality { didSet { defaults.set(pictureQuality.rawValue, forKey: "pictureQuality") } }
    @Published public var verboseLogging: Bool {
        didSet {
            defaults.set(verboseLogging, forKey: "verboseLogging")
            LogConfiguration.minimumLevel = verboseLogging ? .debug : .info
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "clipboardSync": true,
            "autoReconnect": true,
            "showPerformanceHUD": false,
            "defaultScalingMode": ScalingMode.fit.rawValue,
            "touchInputMode": TouchInputMode.touch.rawValue,
            "forwardAppShortcuts": false,
            "autoHideToolbar": true,
            "verboseLogging": false,
            "pictureQuality": PictureQuality.balanced.rawValue,
        ])
        clipboardSync = defaults.bool(forKey: "clipboardSync")
        autoReconnect = defaults.bool(forKey: "autoReconnect")
        showPerformanceHUD = defaults.bool(forKey: "showPerformanceHUD")
        defaultScalingMode = ScalingMode(rawValue: defaults.string(forKey: "defaultScalingMode") ?? "") ?? .fit
        touchInputMode = TouchInputMode(rawValue: defaults.string(forKey: "touchInputMode") ?? "") ?? .touch
        forwardAppShortcuts = defaults.bool(forKey: "forwardAppShortcuts")
        autoHideToolbar = defaults.bool(forKey: "autoHideToolbar")
        verboseLogging = defaults.bool(forKey: "verboseLogging")
        pictureQuality = PictureQuality(rawValue: defaults.string(forKey: "pictureQuality") ?? "") ?? .balanced
        LogConfiguration.minimumLevel = verboseLogging ? .debug : .info
    }
}

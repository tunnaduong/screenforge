import RDInput
import Foundation

/// Delay-based congestion controller for the video bitrate (agent side).
///
/// Signals: round-trip time relative to the best observed RTT (queueing delay), frames the agent
/// had to skip because the transport was backed up, and frames the client dropped.
/// Policy: multiplicative decrease on congestion, gentle additive-ish increase after a stable
/// period, and frame-rate reduction only once bitrate is at its floor — this keeps quality changes
/// gradual so the picture never "jumps".
public struct AdaptiveBitrateController: Sendable {
    public struct Decision: Sendable, Equatable {
        public var bitrate: Int
        public var frameRate: Int
    }

    public let minBitrate: Int
    public let maxBitrate: Int
    public let maxFrameRate: Int
    public let minFrameRate: Int
    public private(set) var bitrate: Int
    public private(set) var frameRate: Int

    private var baseRTT: Double?
    private var stableIntervals = 0
    private var holdIntervals = 0

    /// Queueing delay (ms above base RTT) considered congestion.
    public var congestionDelayMs: Double = 40

    public init(initialBitrate: Int, minBitrate: Int = 1_500_000, maxBitrate: Int = 60_000_000, maxFrameRate: Int = 60, minFrameRate: Int = 30) {
        self.minBitrate = minBitrate
        self.maxBitrate = max(maxBitrate, minBitrate)
        self.maxFrameRate = maxFrameRate
        self.minFrameRate = min(minFrameRate, maxFrameRate)
        bitrate = min(max(initialBitrate, minBitrate), self.maxBitrate)
        frameRate = maxFrameRate
    }

    /// Feed one measurement interval (~1 s). Returns a decision when something should change.
    public mutating func update(rttMs: Double, skippedFrames: Int, clientDroppedFrames: Int) -> Decision? {
        // Track the floor RTT, letting it drift up slowly so route changes are tolerated.
        if let base = baseRTT {
            baseRTT = rttMs < base ? rttMs : base + (rttMs - base) * 0.02
        } else {
            baseRTT = rttMs
        }
        let queueingDelay = rttMs - (baseRTT ?? rttMs)
        let congested = queueingDelay > congestionDelayMs || skippedFrames > 2 || clientDroppedFrames > 5
        let before = Decision(bitrate: bitrate, frameRate: frameRate)

        if congested {
            stableIntervals = 0
            holdIntervals = 2 // wait before probing upward again
            if bitrate > minBitrate {
                bitrate = max(minBitrate, Int(Double(bitrate) * 0.7))
            } else if frameRate > minFrameRate {
                frameRate = minFrameRate
            }
        } else if holdIntervals > 0 {
            holdIntervals -= 1
        } else {
            stableIntervals += 1
            if stableIntervals >= 3 {
                if frameRate < maxFrameRate {
                    frameRate = maxFrameRate
                } else {
                    bitrate = min(maxBitrate, Int(Double(bitrate) * 1.1))
                }
                stableIntervals = 0
            }
        }
        let after = Decision(bitrate: bitrate, frameRate: frameRate)
        return after == before ? nil : after
    }
}

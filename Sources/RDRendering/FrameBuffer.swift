import Foundation
import os
import RDCodec

/// Single-slot "mailbox" between the decoder and the renderer.
///
/// The decoder always overwrites the slot; the renderer always draws the newest frame. Intermediate
/// frames that arrive faster than the display refreshes are skipped, which is what minimizes
/// glass-to-glass latency (no queue builds up behind vsync).
public final class FrameBuffer: @unchecked Sendable {
    private struct State {
        var frame: DecodedFrame?
        var generation: UInt64 = 0
        var overwritten: UInt64 = 0
        var lastConsumedGeneration: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let callback = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    public init() {}

    /// Invoked (on the producer's thread) after each push.
    public func setOnNewFrame(_ handler: (@Sendable () -> Void)?) {
        callback.withLock { $0 = handler }
    }

    public func push(_ frame: DecodedFrame) {
        state.withLock { s in
            if s.generation != s.lastConsumedGeneration, s.frame != nil { s.overwritten += 1 }
            s.frame = frame
            s.generation += 1
        }
        callback.withLock { $0 }?()
    }

    /// The newest frame and its generation, marking it consumed.
    public func consume() -> (frame: DecodedFrame, generation: UInt64, isNew: Bool)? {
        state.withLock { s in
            guard let frame = s.frame else { return nil }
            let isNew = s.generation != s.lastConsumedGeneration
            s.lastConsumedGeneration = s.generation
            return (frame, s.generation, isNew)
        }
    }

    public var latest: DecodedFrame? { state.withLock { $0.frame } }

    /// Frames replaced before the renderer ever drew them.
    public var skippedFrames: UInt64 { state.withLock { $0.overwritten } }

    public func clear() {
        state.withLock { s in
            s.frame = nil
            s.lastConsumedGeneration = s.generation
        }
    }
}

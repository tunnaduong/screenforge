import Foundation
import os

// MARK: - Time

public enum MonotonicClock {
    /// Nanoseconds from a monotonic clock that does not jump with wall-clock changes.
    @inline(__always)
    public static func nowNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    @inline(__always)
    public static func millis(since start: UInt64) -> Double {
        Double(nowNanos() &- start) / 1_000_000
    }
}

// MARK: - Backoff

/// Exponential backoff with bounded, injectable jitter (deterministic in tests).
public struct ExponentialBackoff: Sendable {
    public var initial: TimeInterval
    public var multiplier: Double
    public var maximum: TimeInterval
    /// Fraction (0…1) of the delay that may be randomly removed to avoid thundering herds.
    public var jitter: Double

    public init(initial: TimeInterval = 0.5, multiplier: Double = 2, maximum: TimeInterval = 8, jitter: Double = 0.2) {
        self.initial = initial
        self.multiplier = multiplier
        self.maximum = maximum
        self.jitter = min(max(jitter, 0), 1)
    }

    /// Delay before retry `attempt` (1-based). `random` must return a value in 0…1.
    public func delay(forAttempt attempt: Int, random: () -> Double = { Double.random(in: 0...1) }) -> TimeInterval {
        let exponent = Double(max(attempt - 1, 0))
        let base = min(initial * pow(multiplier, exponent), maximum)
        return base * (1 - jitter * random())
    }
}

// MARK: - Rolling statistics

/// Exponentially-weighted moving average.
public struct EWMA: Sendable {
    public private(set) var value: Double?
    public let alpha: Double

    public init(alpha: Double = 0.2) { self.alpha = alpha }

    public mutating func add(_ sample: Double) {
        if let v = value { value = v + alpha * (sample - v) } else { value = sample }
    }

    public mutating func reset() { value = nil }
}

/// Counts events and bytes per second over a sliding window.
public struct RateMeter: Sendable {
    private var events: [(time: UInt64, amount: Double)] = []
    private let window: UInt64

    public init(windowSeconds: Double = 1.0) {
        window = UInt64(windowSeconds * 1_000_000_000)
    }

    public mutating func record(_ amount: Double = 1, at time: UInt64 = MonotonicClock.nowNanos()) {
        events.append((time, amount))
        trim(now: time)
    }

    /// Amount per second over the window.
    public mutating func rate(now: UInt64 = MonotonicClock.nowNanos()) -> Double {
        trim(now: now)
        let total = events.reduce(0) { $0 + $1.amount }
        return total / (Double(window) / 1_000_000_000)
    }

    private mutating func trim(now: UInt64) {
        let cutoff = now > window ? now - window : 0
        if let idx = events.firstIndex(where: { $0.time >= cutoff }) {
            if idx > 0 { events.removeFirst(idx) }
        } else {
            events.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - Performance snapshot (HUD)

public struct PerformanceSnapshot: Sendable, Equatable {
    public var fps: Double = 0
    public var rttMs: Double?
    public var bitrateMbps: Double = 0
    public var decodeMs: Double?
    public var renderMs: Double?
    /// `nil` when the transport (TCP) hides loss from the application.
    public var packetLossPercent: Double?
    public var width: Int = 0
    public var height: Int = 0
    public var codec: String = "—"
    public var framesDropped: Int = 0

    public init() {}
}

// MARK: - Async helpers

public struct TimeoutError: Error, LocalizedError, Sendable {
    public let seconds: Double
    public init(seconds: Double) { self.seconds = seconds }
    public var errorDescription: String? { "Operation timed out after \(seconds)s" }
}

/// Runs `operation`, throwing `TimeoutError` if it does not finish within `seconds`.
public func withTimeout<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}

/// A one-shot value that can be awaited by many and resolved once. Thread-safe.
public final class OneShot<Value: Sendable>: Sendable {
    private struct State {
        var value: Result<Value, any Error>?
        var waiters: [CheckedContinuation<Value, any Error>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var isResolved: Bool { state.withLock { $0.value != nil } }

    public func resolve(_ result: Result<Value, any Error>) {
        let waiters: [CheckedContinuation<Value, any Error>] = state.withLock { s in
            guard s.value == nil else { return [] }
            s.value = result
            defer { s.waiters.removeAll() }
            return s.waiters
        }
        for w in waiters { w.resume(with: result) }
    }

    public func value() async throws -> Value {
        try await withCheckedThrowingContinuation { cont in
            let existing: Result<Value, any Error>? = state.withLock { s in
                if let v = s.value { return v }
                s.waiters.append(cont)
                return nil
            }
            if let existing { cont.resume(with: existing) }
        }
    }
}

extension Data {
    /// Lowercase hex string.
    public var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

/// Wraps a value whose type is not `Sendable` but which is safe to hand to another queue
/// (e.g. immutable IOSurface-backed `CVPixelBuffer`s). Use sparingly and document why.
public struct UncheckedSendable<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) { self.value = value }
}

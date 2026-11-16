import Foundation
import os
import RDCore
import RDProtocol

/// Platform pasteboard abstraction (all calls happen on the main queue).
public protocol PasteboardAdapter: AnyObject {
    /// Monotonic counter that changes whenever the pasteboard content changes.
    var changeCount: Int { get }
    /// Reads supported representations, skipping any that would exceed `maxBytes` in total.
    func readItems(maxBytes: Int) -> [ClipboardItem]
    /// Replaces the pasteboard content. Returns the resulting `changeCount`.
    @discardableResult func write(_ items: [ClipboardItem]) -> Int
}

/// Test double.
public final class InMemoryPasteboard: PasteboardAdapter {
    public private(set) var changeCount = 0
    public private(set) var items: [ClipboardItem] = []

    public init() {}

    public func readItems(maxBytes: Int) -> [ClipboardItem] {
        var total = 0
        return items.filter { item in
            total += item.data.count
            return total <= maxBytes
        }
    }

    @discardableResult
    public func write(_ items: [ClipboardItem]) -> Int {
        self.items = items
        changeCount += 1
        return changeCount
    }

    /// Simulates the local user copying something.
    public func userCopied(_ items: [ClipboardItem]) {
        write(items)
    }
}

/// Bidirectional clipboard synchronization with loop prevention.
///
/// Local changes are detected by polling `changeCount` (no platform offers push notifications for
/// the general pasteboard). When remote content is applied, the resulting change count is
/// remembered so it is not echoed back. Contents are never logged.
public final class ClipboardSyncService: @unchecked Sendable {
    public static let maxPayloadBytes = 8 * 1024 * 1024

    private let pasteboard: any PasteboardAdapter
    private let pollInterval: TimeInterval
    private let queue: DispatchQueue
    private var timer: (any DispatchSourceTimer)?
    private var lastSeenChangeCount: Int
    private var sequence: UInt64 = 0
    private var onLocalChange: (@Sendable (ClipboardPayload) -> Void)?
    private let log = Log("clipboard")
    private let enabledState = OSAllocatedUnfairLock(initialState: true)

    public init(pasteboard: any PasteboardAdapter, pollInterval: TimeInterval = 0.5, queue: DispatchQueue = .main) {
        self.pasteboard = pasteboard
        self.pollInterval = pollInterval
        self.queue = queue
        lastSeenChangeCount = pasteboard.changeCount
    }

    public var isEnabled: Bool {
        get { enabledState.withLock { $0 } }
        set { enabledState.withLock { $0 = newValue } }
    }

    /// Starts watching for local changes. Content present before `start` is not sent
    /// (avoids leaking whatever happened to be on the clipboard when the session began).
    public func start(onLocalChange: @escaping @Sendable (ClipboardPayload) -> Void) {
        queue.async { [self] in
            self.onLocalChange = onLocalChange
            lastSeenChangeCount = pasteboard.changeCount
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            onLocalChange = nil
        }
    }

    /// Checks for a local change now (also used by tests). Must run on `queue`.
    public func poll() {
        let current = pasteboard.changeCount
        guard current != lastSeenChangeCount else { return }
        lastSeenChangeCount = current
        guard isEnabled, let onLocalChange else { return }
        let items = pasteboard.readItems(maxBytes: Self.maxPayloadBytes)
        guard !items.isEmpty else { return }
        sequence += 1
        log.debug("Local clipboard changed (\(items.count) representations, \(items.reduce(0) { $0 + $1.data.count }) bytes)")
        onLocalChange(ClipboardPayload(sequence: sequence, items: items))
    }

    /// Applies clipboard content received from the peer.
    public func applyRemote(_ payload: ClipboardPayload) {
        guard isEnabled, !payload.items.isEmpty else { return }
        queue.async { [self] in
            lastSeenChangeCount = pasteboard.write(payload.items)
            log.debug("Applied remote clipboard (\(payload.items.count) representations)")
        }
    }
}

import Foundation
import Observation

/// Per-server `@Observable` runtime state so updates to one server (logs, traffic, status,
/// capabilities, sessions) only invalidate views observing that specific server.
@MainActor
@Observable
final class ServerRuntime {
    static let maxLogEntries = 2000
    static let maxTrafficEvents = 200
    static let maxTrafficBytes = 2 * 1024 * 1024 // 2 MB per server

    var status: ServerStatus = .stopped
    private(set) var logs: [LogEntry] = []
    var capabilities: MCPServerCapabilitiesSnapshot?
    var isInspecting = false
    private(set) var traffic: [MCPTrafficEvent] = []
    var sessions: [MCPClientSession] = []
    private(set) var crashCount = 0
    var restartingAt: Date?
    var iconData: Data?

    @ObservationIgnored var crashPolicy = CrashBackoffPolicy()
    @ObservationIgnored var restartTask: Task<Void, Never>?
    @ObservationIgnored var inspectTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLogs: [LogEntry] = []
    @ObservationIgnored private var logFlushScheduled = false
    @ObservationIgnored private var trafficBytes = 0

    // MARK: - Batched In-Place Logs

    /// Queues a log entry and coalesces bursts onto a single runloop tick to avoid
    /// per-line SwiftUI observation churn and `NSTextView` layout thrashing.
    func enqueueLog(_ entry: LogEntry) {
        pendingLogs.append(entry)
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        Task { @MainActor [weak self] in
            self?.flushPendingLogs()
        }
    }

    func flushPendingLogs() {
        logFlushScheduled = false
        guard !pendingLogs.isEmpty else { return }

        let batch = pendingLogs
        pendingLogs.removeAll(keepingCapacity: true)

        // Mutate `logs` in place (avoiding copy-on-write duplication from local copies).
        logs.append(contentsOf: batch)
        let overflow = logs.count - Self.maxLogEntries
        if overflow > 0 {
            logs.removeFirst(overflow)
        }
    }

    func clearLogs() {
        pendingLogs.removeAll(keepingCapacity: false)
        logs.removeAll(keepingCapacity: false)
    }

    // MARK: - Byte-Bounded Traffic History

    func appendTrafficEvent(_ event: MCPTrafficEvent) {
        traffic.insert(event, at: 0)
        trafficBytes += event.approximateByteCount

        while traffic.count > Self.maxTrafficEvents
                || (traffic.count > 1 && trafficBytes > Self.maxTrafficBytes) {
            if let removed = traffic.popLast() {
                trafficBytes = max(0, trafficBytes - removed.approximateByteCount)
            }
        }
    }

    func clearTraffic() {
        traffic.removeAll(keepingCapacity: false)
        trafficBytes = 0
    }

    func recentCallsPerMinute(now: Date = Date()) -> Int {
        let cutoff = now.addingTimeInterval(-60)
        var count = 0
        for event in traffic {
            if event.timestamp >= cutoff {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    // MARK: - Crash Tracking & Cleanup

    func recordCrash(at date: Date = Date()) -> CrashBackoffPolicy.Decision {
        let decision = crashPolicy.recordCrash(at: date)
        crashCount = crashPolicy.totalCrashCount
        return decision
    }

    func resetCrashStreak() {
        crashPolicy.resetStreak()
    }

    func cancelTasks() {
        restartTask?.cancel()
        restartTask = nil
        restartingAt = nil
        inspectTask?.cancel()
        inspectTask = nil
        isInspecting = false
    }
}

import Foundation

/// Live execution state of an individual managed MCP server process.
enum ServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32, startedAt: Date)
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .starting, .running:
            return true
        case .stopped, .stopping, .failed:
            return false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var startedAt: Date? {
        if case .running(_, let date) = self { return date }
        return nil
    }

    var pid: Int32? {
        if case .running(let pid, _) = self { return pid }
        return nil
    }

    /// Stable machine-readable status string exposed by the localhost HTTP API (`/api/servers`).
    var apiStatusString: String {
        switch self {
        case .stopped: "stopped"
        case .starting: "starting"
        case .running: "running"
        case .stopping: "stopping"
        case .failed: "failed"
        }
    }
}

/// Result of resolving a server executable against the user's shell PATH.
enum ExecutableLookup: Equatable, Sendable {
    case found(path: String)
    case notFound(command: String)
}

/// A single timestamped log line captured from a managed server process or bridge lifecycle event.
struct LogEntry: Identifiable, Hashable, Sendable {
    enum Stream: String, Sendable {
        case stdout
        case stderr
        case system
    }

    let id: UUID = UUID()
    let timestamp: Date = Date()
    let stream: Stream
    let message: String
}

import Foundation

/// Runtime lifecycle status of a managed MCP server process.
enum ServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32, port: Int)
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .starting, .running:
            true
        case .stopped, .stopping, .failed:
            false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var internalPort: Int? {
        if case .running(_, let port) = self { return port }
        return nil
    }

    var apiStatusString: String {
        switch self {
        case .stopped: "stopped"
        case .starting: "starting"
        case .running: "running"
        case .stopping: "stopping"
        case .failed: "failed"
        }
    }

    var displayLabel: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting..."
        case .running: "Running"
        case .stopping: "Stopping..."
        case .failed: "Failed"
        }
    }
}

/// Lifecycle state of the local Warplet Bridge HTTP server (`127.0.0.1:<port>`).
enum BridgeServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case listening(port: Int)
    case failed(String)

    var listeningPort: Int? {
        if case .listening(let port) = self { return port }
        return nil
    }
}

/// A single timestamped log line captured from a managed server process or bridge lifecycle event.
struct LogEntry: Identifiable, Hashable, Sendable {
    enum Stream: String, Sendable {
        case stdout
        case stderr
        case system
    }

    let id: UUID
    let timestamp: Date
    let stream: Stream
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        stream: Stream,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.stream = stream
        self.message = message
    }
}

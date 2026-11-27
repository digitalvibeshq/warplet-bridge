import Foundation

/// Pure exponential-backoff policy governing automatic restarts after unexpected process crashes.
struct CrashBackoffPolicy: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        case retry(delaySeconds: Int, attempt: Int, maxAttempts: Int)
        case giveUp(attempts: Int)
    }

    let maxRapidRestarts: Int
    let rapidWindowSeconds: TimeInterval
    let baseDelaySeconds: Double
    let maxDelaySeconds: Double

    private(set) var totalCrashCount: Int = 0
    private(set) var consecutiveFailures: Int = 0
    private(set) var lastCrashDate: Date?

    init(
        maxRapidRestarts: Int = 5,
        rapidWindowSeconds: TimeInterval = 180,
        baseDelaySeconds: Double = 2,
        maxDelaySeconds: Double = 32
    ) {
        self.maxRapidRestarts = maxRapidRestarts
        self.rapidWindowSeconds = rapidWindowSeconds
        self.baseDelaySeconds = baseDelaySeconds
        self.maxDelaySeconds = maxDelaySeconds
    }

    mutating func recordCrash(at now: Date) -> Decision {
        totalCrashCount += 1
        if let lastCrashDate, now.timeIntervalSince(lastCrashDate) > rapidWindowSeconds {
            consecutiveFailures = 0
        }
        consecutiveFailures += 1
        lastCrashDate = now

        if consecutiveFailures > maxRapidRestarts {
            return .giveUp(attempts: maxRapidRestarts)
        }

        let exponent = Double(consecutiveFailures - 1)
        let delay = min(baseDelaySeconds * pow(2.0, exponent), maxDelaySeconds)
        return .retry(
            delaySeconds: Int(delay),
            attempt: consecutiveFailures,
            maxAttempts: maxRapidRestarts
        )
    }

    mutating func resetStreak() {
        consecutiveFailures = 0
        lastCrashDate = nil
    }

    mutating func resetAll() {
        totalCrashCount = 0
        consecutiveFailures = 0
        lastCrashDate = nil
    }
}

import Foundation
import Testing
@testable import WarpletBridge

@Suite("CrashBackoffPolicy & BridgeAuth")
struct CrashBackoffAndAuthTests {
    @Test("Produces exponential delays 2/4/8/16/32s then gives up on 6th rapid crash")
    func exponentialBackoffThenGiveUp() {
        var policy = CrashBackoffPolicy(
            maxRapidRestarts: 5,
            rapidWindowSeconds: 180,
            baseDelaySeconds: 2,
            maxDelaySeconds: 32
        )
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        let expectedDelays = [2, 4, 8, 16, 32]
        for (index, expectedDelay) in expectedDelays.enumerated() {
            let decision = policy.recordCrash(at: t0.addingTimeInterval(Double(index * 5)))
            #expect(decision == .retry(delaySeconds: expectedDelay, attempt: index + 1, maxAttempts: 5))
        }

        let sixth = policy.recordCrash(at: t0.addingTimeInterval(30))
        #expect(sixth == .giveUp(attempts: 5))
        #expect(policy.totalCrashCount == 6)
    }

    @Test("Resets consecutive crash streak after rapid window expires")
    func resetsAfterWindowExpiry() {
        var policy = CrashBackoffPolicy(maxRapidRestarts: 5, rapidWindowSeconds: 180)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        _ = policy.recordCrash(at: t0)
        _ = policy.recordCrash(at: t0.addingTimeInterval(5))
        #expect(policy.consecutiveFailures == 2)

        // 200 seconds later (> 180s window) starts back at attempt 1 (2s delay) while preserving totalCrashCount.
        let afterWindow = policy.recordCrash(at: t0.addingTimeInterval(206))
        #expect(afterWindow == .retry(delaySeconds: 2, attempt: 1, maxAttempts: 5))
        #expect(policy.totalCrashCount == 3)
    }

    @Test("Validates Authorization Bearer header in constant time with case-insensitive scheme")
    func bridgeAuthValidation() {
        let token = "wb_live_secret_token_12345"

        #expect(BridgeAuth.authorizationHeader("Bearer \(token)", matches: token) == true)
        #expect(BridgeAuth.authorizationHeader("bearer \(token)", matches: token) == true)
        #expect(BridgeAuth.authorizationHeader("BEARER \(token)", matches: token) == true)

        #expect(BridgeAuth.authorizationHeader("Bearer wrong", matches: token) == false)
        #expect(BridgeAuth.authorizationHeader("Basic \(token)", matches: token) == false)
        #expect(BridgeAuth.authorizationHeader(token, matches: token) == false)
        #expect(BridgeAuth.authorizationHeader(nil, matches: token) == false)
        #expect(BridgeAuth.authorizationHeader("Bearer ", matches: "") == false)
    }
}

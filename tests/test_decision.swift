// SPDX-License-Identifier: GPL-3.0-only

import Foundation

@main
struct TestDecision {
    static func main() {
        var failureCount = 0
        var checkCount = 0

        func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
            checkCount += 1
            if !condition() {
                failureCount += 1
                fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
            }
        }

        func makeRecord(
            id: UInt32,
            builtinFlag: Int32 = 0,
            isOnline: Bool = true,
            isActive: Bool = true,
            isAsleep: Bool = false,
            isMirrorSecondary: Bool = false,
            metadata: DisplayMetadata? = DisplayMetadata(isAirPlay: false, isVirtual: false, isSidecar: false)
        ) -> DisplayRecord {
            DisplayRecord(
                id: id,
                builtinFlag: builtinFlag,
                isOnline: isOnline,
                isActive: isActive,
                isAsleep: isAsleep,
                isMirrorSecondary: isMirrorSecondary,
                metadata: metadata
            )
        }

        // 1. CGDisplayIsBuiltin validation (-1 invalid must never match built-in)
        expect(isConfirmedBuiltinFlag(1), "flag 1 is built-in")
        expect(!isConfirmedBuiltinFlag(0), "flag 0 is not built-in")
        expect(!isConfirmedBuiltinFlag(-1), "flag -1 (invalid display ID) is not built-in")
        expect(!isConfirmedBuiltinFlag(2), "flag 2 is not built-in")

        // 2. Display classification: fail-closed + active/awake/mirror checks
        expect(classify(makeRecord(id: 1, builtinFlag: 1)) == .builtin, "built-in display classified as .builtin")
        expect(classify(makeRecord(id: 2)) == .external, "active awake unmirrored external with metadata counts as .external")
        expect(classify(makeRecord(id: 2, metadata: nil)) == .ignored("metadata unavailable"), "missing metadata fails closed")
        expect(classify(makeRecord(id: 2, metadata: DisplayMetadata(isAirPlay: true, isVirtual: false))) == .ignored("AirPlay"), "AirPlay ignored")
        expect(classify(makeRecord(id: 2, metadata: DisplayMetadata(isAirPlay: false, isVirtual: true))) == .ignored("virtual"), "virtual ignored")
        expect(classify(makeRecord(id: 2, metadata: DisplayMetadata(isAirPlay: false, isVirtual: false, isSidecar: true))) == .ignored("Sidecar"), "Sidecar ignored")
        expect(classify(makeRecord(id: 2, isAsleep: true)) == .ignored("asleep"), "asleep external ignored")
        expect(classify(makeRecord(id: 2, isMirrorSecondary: true)) == .ignored("mirror"), "mirror secondary ignored")
        expect(classify(makeRecord(id: 2, isActive: false)) == .ignored("inactive"), "inactive online external ignored")
        expect(classify(makeRecord(id: 2, isOnline: false)) == .ignored("offline"), "offline external ignored")
        expect(classify(makeRecord(id: 99, builtinFlag: -1)) == .invalid, "invalid builtinFlag (-1) classified as .invalid")
        expect(classify(makeRecord(id: 0, builtinFlag: 1)) == .invalid, "null display ID 0 classified as .invalid")

        // 3. Built-in display resolution and stale/reassigned cache rejection
        do {
            let builtinOnline = [makeRecord(id: 1, builtinFlag: 1), makeRecord(id: 2)]
            expect(resolveBuiltinDisplay(records: builtinOnline, cachedBuiltinID: nil) == .online(1), "finds online built-in")

            let builtinOffline = [makeRecord(id: 2)]
            expect(resolveBuiltinDisplay(records: builtinOffline, cachedBuiltinID: 1) == .cached(1), "falls back to cached ID when unused")

            let reassigned = [makeRecord(id: 1, builtinFlag: 0)]
            expect(resolveBuiltinDisplay(records: reassigned, cachedBuiltinID: 1) == .cacheInvalidated(1), "rejects cached ID reassigned to external")

            let invalidOnline = [makeRecord(id: 1, builtinFlag: -1)]
            expect(resolveBuiltinDisplay(records: invalidOnline, cachedBuiltinID: 1) == .cacheInvalidated(1), "rejects cached ID with invalid flag")

            expect(resolveBuiltinDisplay(records: builtinOffline, cachedBuiltinID: nil) == .notFound, "returns notFound without cache")
            expect(resolveBuiltinDisplay(records: builtinOffline, cachedBuiltinID: 0) == .notFound, "rejects zero cached ID")
        }

        // 4. Full 8-state truth table for desiredAction
        expect(desiredAction(hasExternal: true, builtinActive: true, paused: false) == .disable, "auto + ext + on -> disable")
        expect(desiredAction(hasExternal: true, builtinActive: false, paused: false) == nil, "auto + ext + off -> nil")
        expect(desiredAction(hasExternal: false, builtinActive: true, paused: false) == nil, "auto + no ext + on -> nil")
        expect(desiredAction(hasExternal: false, builtinActive: false, paused: false) == .enable, "auto + no ext + off -> enable")
        expect(desiredAction(hasExternal: true, builtinActive: true, paused: true) == nil, "paused + ext + on -> nil")
        expect(desiredAction(hasExternal: true, builtinActive: false, paused: true) == .enable, "paused + ext + off -> enable (retry failed pause)")
        expect(desiredAction(hasExternal: false, builtinActive: true, paused: true) == nil, "paused + no ext + on -> nil")
        expect(desiredAction(hasExternal: false, builtinActive: false, paused: true) == .enable, "paused + no ext + off -> enable")

        // 5. Retry delay calculations
        expect(retryDelay(for: .disable, attempts: 0, hasExternal: true) == 0, "attempt 0 has 0 delay")
        expect(retryDelay(for: .disable, attempts: 1, hasExternal: true) == 3, "disable attempt 1 -> 3s")
        expect(retryDelay(for: .disable, attempts: 2, hasExternal: true) == 6, "disable attempt 2 -> 6s")
        expect(retryDelay(for: .disable, attempts: 3, hasExternal: true) == 12, "disable attempt 3 -> 12s")
        expect(retryDelay(for: .disable, attempts: 6, hasExternal: true) == 60, "disable caps at 60s")
        expect(retryDelay(for: .disable, attempts: 100, hasExternal: true) == 60, "disable large attempt count does not overflow")

        expect(retryDelay(for: .enable, attempts: 0, hasExternal: false) == 0, "urgent enable attempt 0 -> 0s")
        expect(retryDelay(for: .enable, attempts: 1, hasExternal: false) == 2, "urgent enable attempt 1 -> 2s")
        expect(retryDelay(for: .enable, attempts: 2, hasExternal: false) == 4, "urgent enable attempt 2 -> 4s")
        expect(retryDelay(for: .enable, attempts: 3, hasExternal: false) == 8, "urgent enable attempt 3 -> 8s")
        expect(retryDelay(for: .enable, attempts: 4, hasExternal: false) == 10, "urgent enable caps at 10s")
        expect(retryDelay(for: .enable, attempts: 50, hasExternal: false) == 10, "urgent enable large attempt count caps at 10s")

        // 6. State machine: action switch resets backoff (no inherited 60s delay when unplugging external)
        do {
            var state = HandoffState()
            let t0 = Date(timeIntervalSince1970: 1_000)

            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0) == .waitingForSettle(action: .disable, remaining: 2), "initial settle wait")
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(2)) == .execute(action: .disable, attempt: 1), "disable attempt 1")
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(5)) == .execute(action: .disable, attempt: 2), "disable attempt 2")
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(11)) == .execute(action: .disable, attempt: 3), "disable attempt 3")
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(23)) == .execute(action: .disable, attempt: 4), "disable attempt 4")

            // Built-in is now off and external disconnects at t=24; backoff must reset immediately.
            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(24)) == .waitingForSettle(action: .enable, remaining: 2), "switches to enable and settles")
            expect(state.attempts == 0, "attempts reset on disable -> enable switch")
            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(26)) == .execute(action: .enable, attempt: 1), "enable executes immediately after settle without inheriting 24s backoff")
        }

        // 7. State machine: wake/event resets urgent enable backoff
        do {
            var state = HandoffState()
            let t0 = Date(timeIntervalSince1970: 2_000)

            _ = state.step(hasExternal: false, builtinActive: false, paused: false, now: t0)
            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(2)) == .execute(action: .enable, attempt: 1), "urgent enable 1")
            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(4)) == .execute(action: .enable, attempt: 2), "urgent enable 2")
            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(8)) == .execute(action: .enable, attempt: 3), "urgent enable 3")

            if case .waitingForBackoff(action: .enable, _) = state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(10)) {
                expect(true, "waiting for backoff before wake")
            } else {
                expect(false, "expected waitingForBackoff before wake")
            }

            expect(state.step(hasExternal: false, builtinActive: false, paused: false, now: t0.addingTimeInterval(10), resetEnableBackoff: true) == .execute(action: .enable, attempt: 1), "wake resets urgent enable backoff")
        }

        // 8. State machine: macOS revert loop keeps backoff until stable convergence window elapses
        do {
            var state = HandoffState()
            let t0 = Date(timeIntervalSince1970: 3_000)

            _ = state.step(hasExternal: true, builtinActive: true, paused: false, now: t0)
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(2)) == .execute(action: .disable, attempt: 1), "disable 1")
            expect(state.step(hasExternal: true, builtinActive: false, paused: false, now: t0.addingTimeInterval(3)) == .converged(resetAfterAttempts: 1), "brief convergence")
            expect(state.attempts == 1, "attempts preserved across brief convergence")

            _ = state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(4))
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(6)) == .execute(action: .disable, attempt: 2), "disable 2 after revert")
            _ = state.step(hasExternal: true, builtinActive: false, paused: false, now: t0.addingTimeInterval(7))

            _ = state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(8))
            if case .waitingForBackoff(action: .disable, _) = state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(10)) {
                expect(true, "backoff enforced across revert loop")
            } else {
                expect(false, "expected backoff after second revert")
            }
            expect(state.step(hasExternal: true, builtinActive: true, paused: false, now: t0.addingTimeInterval(12)) == .execute(action: .disable, attempt: 3), "disable 3 after 6s backoff")

            _ = state.step(hasExternal: true, builtinActive: false, paused: false, now: t0.addingTimeInterval(13))
            expect(state.attempts == 3, "attempts still 3 at start of convergence")
            _ = state.step(hasExternal: true, builtinActive: false, paused: false, now: t0.addingTimeInterval(43))
            expect(state.attempts == 0, "attempts reset after 30s stable convergence")
        }

        // 9. State machine: paused keeps retrying enable while external is connected
        do {
            var state = HandoffState()
            let t0 = Date(timeIntervalSince1970: 4_000)

            expect(state.step(hasExternal: true, builtinActive: false, paused: true, now: t0) == .waitingForSettle(action: .enable, remaining: 2), "paused waits settle to enable")
            expect(state.step(hasExternal: true, builtinActive: false, paused: true, now: t0.addingTimeInterval(2)) == .execute(action: .enable, attempt: 1), "paused attempts enable 1")
            expect(state.step(hasExternal: true, builtinActive: false, paused: true, now: t0.addingTimeInterval(5)) == .execute(action: .enable, attempt: 2), "paused retries enable 2")
        }

        // 10. Verbose env parsing
        expect(parseTruthyEnvFlag("1"), "1 is truthy")
        expect(parseTruthyEnvFlag("true"), "true is truthy")
        expect(parseTruthyEnvFlag("YES"), "YES is truthy")
        expect(parseTruthyEnvFlag(" on "), "on is truthy")
        expect(!parseTruthyEnvFlag("0"), "0 is falsy")
        expect(!parseTruthyEnvFlag("false"), "false is falsy")
        expect(!parseTruthyEnvFlag(""), "empty is falsy")
        expect(!parseTruthyEnvFlag(nil), "nil is falsy")

        if failureCount > 0 {
            fputs("FAILED: \(failureCount) of \(checkCount) checks failed\n", stderr)
            exit(1)
        }
        print("PASS: all \(checkCount) decision tests passed")
    }
}

// SPDX-License-Identifier: GPL-3.0-only

import Foundation

struct DisplayMetadata: Equatable, Sendable {
    let isAirPlay: Bool
    let isVirtual: Bool
    let isSidecar: Bool

    init(isAirPlay: Bool, isVirtual: Bool, isSidecar: Bool = false) {
        self.isAirPlay = isAirPlay
        self.isVirtual = isVirtual
        self.isSidecar = isSidecar
    }
}

struct DisplayRecord: Equatable, Sendable {
    let id: UInt32
    /// Raw return value from CGDisplayIsBuiltin: 1 = built-in, 0 = external, other (e.g. -1) = invalid.
    let builtinFlag: Int32
    let isOnline: Bool
    let isActive: Bool
    let isAsleep: Bool
    let isMirrorSecondary: Bool
    /// Nil when CoreDisplay symbol or display info dictionary is unavailable.
    let metadata: DisplayMetadata?
}

enum DisplayClassification: Equatable, Sendable {
    case builtin
    case external
    case ignored(String)
    case invalid
}

enum BuiltinResolution: Equatable, Sendable {
    case online(UInt32)
    case cached(UInt32)
    case cacheInvalidated(UInt32)
    case notFound
}

enum HandoffAction: Equatable, Sendable {
    case disable
    case enable
}

struct HandoffConfig: Equatable, Sendable {
    var settleSeconds: TimeInterval = 2.0
    var pollSeconds: TimeInterval = 3.0
    var maxDisableRetryDelaySeconds: TimeInterval = 60.0
    var urgentEnableBaseRetryDelaySeconds: TimeInterval = 2.0
    var maxUrgentEnableRetryDelaySeconds: TimeInterval = 10.0
    var stableConvergenceResetSeconds: TimeInterval = 30.0
}

enum HandoffStepResult: Equatable, Sendable {
    case converged(resetAfterAttempts: Int?)
    case waitingForSettle(action: HandoffAction, remaining: TimeInterval)
    case waitingForBackoff(action: HandoffAction, remaining: TimeInterval)
    case execute(action: HandoffAction, attempt: Int)
}

func isConfirmedBuiltinFlag(_ flag: Int32) -> Bool {
    flag == 1
}

/// Fail-closed classifier: a display counts as a usable physical external monitor only when
/// CoreDisplay metadata is readable, AirPlay/Sidecar/virtual flags are false, and the display
/// is online, active, awake, and not a mirror secondary.
func ignoredReason(for record: DisplayRecord) -> String? {
    if record.id == 0 {
        return "invalid display ID"
    }
    if record.builtinFlag != 0 {
        return record.builtinFlag == 1 ? nil : "invalid display ID"
    }
    guard let metadata = record.metadata else {
        return "metadata unavailable"
    }
    if metadata.isAirPlay { return "AirPlay" }
    if metadata.isSidecar { return "Sidecar" }
    if metadata.isVirtual { return "virtual" }
    if !record.isOnline { return "offline" }
    if record.isAsleep { return "asleep" }
    if record.isMirrorSecondary { return "mirror" }
    if !record.isActive { return "inactive" }
    return nil
}

func classify(_ record: DisplayRecord) -> DisplayClassification {
    if record.id == 0 { return .invalid }
    if isConfirmedBuiltinFlag(record.builtinFlag) { return .builtin }
    if record.builtinFlag != 0 { return .invalid }
    if let reason = ignoredReason(for: record) {
        return .ignored(reason)
    }
    return .external
}

func resolveBuiltinDisplay(records: [DisplayRecord], cachedBuiltinID: UInt32?) -> BuiltinResolution {
    if let builtin = records.first(where: { $0.id != 0 && $0.isOnline && isConfirmedBuiltinFlag($0.builtinFlag) }) {
        return .online(builtin.id)
    }
    guard let cached = cachedBuiltinID, cached != 0 else {
        return .notFound
    }
    // Reject cached ID if Quartz reassigned it to a non-built-in online or active display.
    if records.contains(where: { $0.id == cached && !isConfirmedBuiltinFlag($0.builtinFlag) }) {
        return .cacheInvalidated(cached)
    }
    return .cached(cached)
}

func usableExternalDisplays(from records: [DisplayRecord]) -> [DisplayRecord] {
    records.filter { classify($0) == .external }
}

func desiredAction(hasExternal: Bool, builtinActive: Bool, paused: Bool) -> HandoffAction? {
    if paused {
        // Pausing keeps the built-in display on: never disable, and retry enabling if it is still off.
        return builtinActive ? nil : .enable
    }
    if hasExternal && builtinActive {
        return .disable
    }
    if !hasExternal && !builtinActive {
        return .enable
    }
    return nil
}

func retryDelay(
    for action: HandoffAction,
    attempts: Int,
    hasExternal: Bool,
    config: HandoffConfig = HandoffConfig()
) -> TimeInterval {
    guard attempts > 0 else { return 0 }
    let exponent = Double(min(attempts - 1, 20))
    if action == .enable && !hasExternal {
        return min(config.urgentEnableBaseRetryDelaySeconds * pow(2, exponent), config.maxUrgentEnableRetryDelaySeconds)
    }
    return min(config.pollSeconds * pow(2, exponent), config.maxDisableRetryDelaySeconds)
}

func parseTruthyEnvFlag(_ value: String?) -> Bool {
    guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
        return false
    }
    return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
}

struct HandoffState: Equatable, Sendable {
    var pendingAction: HandoffAction?
    var pendingSince: Date?
    var lastAction: HandoffAction?
    var attempts: Int = 0
    var lastAttempt: Date = .distantPast
    var convergedSince: Date?
    private var reportedConvergence: Bool = false

    mutating func step(
        hasExternal: Bool,
        builtinActive: Bool,
        paused: Bool,
        now: Date,
        resetEnableBackoff: Bool = false,
        config: HandoffConfig = HandoffConfig()
    ) -> HandoffStepResult {
        guard let action = desiredAction(hasExternal: hasExternal, builtinActive: builtinActive, paused: paused) else {
            pendingAction = nil
            pendingSince = nil

            var reportedAttempts: Int?
            if attempts > 0 && !reportedConvergence {
                reportedAttempts = attempts
                reportedConvergence = true
            }

            if convergedSince == nil {
                convergedSince = now
            }

            // Reset immediately after enabling, when paused, or when no external monitor remains.
            // For `.disable`, require a stability window so macOS revert loops still trigger backoff.
            let shouldResetImmediately = lastAction == .enable || paused || !hasExternal
            let stayedStable = convergedSince.map {
                now.timeIntervalSince($0) >= config.stableConvergenceResetSeconds
            } ?? false

            if shouldResetImmediately || stayedStable {
                attempts = 0
                lastAttempt = .distantPast
                lastAction = nil
                reportedConvergence = false
            }

            return .converged(resetAfterAttempts: reportedAttempts)
        }

        convergedSince = nil
        reportedConvergence = false

        // Switching action direction (e.g. disable -> enable) must never inherit prior backoff.
        if let previous = lastAction, previous != action {
            attempts = 0
            lastAttempt = .distantPast
            lastAction = nil
        }

        if resetEnableBackoff && action == .enable {
            lastAttempt = .distantPast
            if !hasExternal {
                attempts = 0
            }
        }

        if pendingAction != action {
            pendingAction = action
            pendingSince = now
        }

        if let since = pendingSince {
            let elapsed = now.timeIntervalSince(since)
            if elapsed < config.settleSeconds {
                return .waitingForSettle(action: action, remaining: config.settleSeconds - elapsed)
            }
        }

        let delay = retryDelay(for: action, attempts: attempts, hasExternal: hasExternal, config: config)
        let sinceLast = now.timeIntervalSince(lastAttempt)
        if sinceLast < delay {
            return .waitingForBackoff(action: action, remaining: delay - sinceLast)
        }

        attempts += 1
        lastAttempt = now
        lastAction = action
        return .execute(action: action, attempt: attempts)
    }
}

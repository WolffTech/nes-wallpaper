// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation

enum HelperPacingMode: Equatable {
    case fullRate
    case lowPowerBatched

    init(lowPower: Bool, liveInputActive: Bool) {
        self = (lowPower && !liveInputActive) ? .lowPowerBatched : .fullRate
    }

    var framesPerWake: Int {
        switch self {
        case .fullRate: 1
        case .lowPowerBatched: 2
        }
    }
}

enum HelperQoSPhase: Equatable {
    case fastForward
    case playback
    case liveInput

    init(liveInputActive: Bool) {
        self = liveInputActive ? .liveInput : .playback
    }

    var qosClass: qos_class_t {
        switch self {
        case .fastForward: QOS_CLASS_UTILITY
        case .playback: QOS_CLASS_USER_INITIATED
        case .liveInput: QOS_CLASS_USER_INTERACTIVE
        }
    }
}

struct FramePacer {
    static let framePeriodNanos: UInt64 = 16_639_267

    private enum State {
        case idle
        case scheduled(deadline: UInt64, mode: HelperPacingMode)
        case completed(deadline: UInt64, mode: HelperPacingMode)
    }

    private var state: State = .idle

    static func stepNanos(for mode: HelperPacingMode) -> UInt64 {
        framePeriodNanos * UInt64(mode.framesPerWake)
    }

    static func nextAlignedDeadline(after now: UInt64, mode: HelperPacingMode) -> UInt64 {
        let step = stepNanos(for: mode)
        let remainder = now % step
        let delta = step - remainder
        return now > UInt64.max - delta ? UInt64.max : now + delta
    }

    mutating func reset() {
        state = .idle
    }

    mutating func nextDeadline(now: UInt64, mode: HelperPacingMode) -> UInt64 {
        let deadline: UInt64
        switch state {
        case .scheduled(let existing, let existingMode)
            where existingMode == mode && existing > now:
            deadline = existing
        case .completed(let previous, let previousMode)
            where previousMode == mode:
            let step = Self.stepNanos(for: mode)
            let candidate = previous > UInt64.max - step ? UInt64.max : previous + step
            deadline = candidate > now
                ? candidate
                : Self.nextAlignedDeadline(after: now, mode: mode)
        default:
            deadline = Self.nextAlignedDeadline(after: now, mode: mode)
        }
        state = .scheduled(deadline: deadline, mode: mode)
        return deadline
    }

    mutating func markWakeCompleted() {
        if case .scheduled(let deadline, let mode) = state {
            state = .completed(deadline: deadline, mode: mode)
        }
    }
}

final class ControlState {
    struct Snapshot: Equatable {
        let quit: Bool
        let paused: Bool
        let lowPower: Bool
        let takenOver: Bool
        let pad: UInt8
        let saverMirrorPath: String?
        let version: UInt64
    }

    private let lock = NSLock()
    private let wakeup = DispatchSemaphore(value: 0)
    private var wantQuit = false
    private var paused = false
    private var lowPowerMode: Bool
    private var takenOver = false
    private var padButtons: UInt8 = 0
    private var saverMirrorPath: String?
    private var version: UInt64 = 0

    init(lowPowerMode: Bool, saverMirrorPath: String? = nil) {
        self.lowPowerMode = lowPowerMode
        self.saverMirrorPath = saverMirrorPath
    }

    func setQuit() {
        updateControl {
            guard !wantQuit else { return false }
            wantQuit = true
            return true
        }
    }

    func setPaused(_ value: Bool) {
        updateControl {
            guard paused != value else { return false }
            paused = value
            return true
        }
    }

    func setLowPowerMode(_ value: Bool) {
        updateControl {
            guard lowPowerMode != value else { return false }
            lowPowerMode = value
            return true
        }
    }

    func setTakenOver(_ value: Bool) {
        updateControl {
            if !value { padButtons = 0 }
            guard takenOver != value else { return false }
            takenOver = value
            return true
        }
    }

    func setPadButtons(_ value: UInt8) {
        lock.lock()
        padButtons = value
        lock.unlock()
    }

    func setSaverMirrorPath(_ path: String?) {
        updateControl {
            guard saverMirrorPath != path else { return false }
            saverMirrorPath = path
            return true
        }
    }

    func read() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            quit: wantQuit,
            paused: paused,
            lowPower: lowPowerMode,
            takenOver: takenOver,
            pad: padButtons,
            saverMirrorPath: saverMirrorPath,
            version: version)
    }

    func waitUntilRunnable(activeMirrorPath: String? = nil) -> (quit: Bool, resumed: Bool) {
        var waited = false
        while true {
            drainWakeups()
            let snapshot = read()
            if snapshot.quit || !snapshot.paused
                || snapshot.saverMirrorPath != activeMirrorPath
            {
                return (snapshot.quit, waited && !snapshot.paused)
            }
            waited = true
            wakeup.wait()
        }
    }

    func sleepUntil(
        _ deadline: UInt64,
        whileVersionIs expectedVersion: UInt64,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) -> Bool {
        while true {
            drainWakeups()
            if currentVersion() != expectedVersion { return false }
            let current = now()
            if current >= deadline { return true }
            let remaining = deadline - current
            let waitNanos = Int(min(remaining, UInt64(Int.max)))
            _ = wakeup.wait(timeout: .now() + .nanoseconds(waitNanos))
            if currentVersion() != expectedVersion { return false }
        }
    }

    private func updateControl(_ mutate: () -> Bool) {
        lock.lock()
        let changed = mutate()
        if changed { version &+= 1 }
        lock.unlock()
        if changed { wakeup.signal() }
    }

    private func currentVersion() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return version
    }

    private func drainWakeups() {
        while wakeup.wait(timeout: .now()) == .success {}
    }
}

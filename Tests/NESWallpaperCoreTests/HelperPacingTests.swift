// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

import Foundation
import XCTest
@testable import nes_helper

final class HelperPacingTests: XCTestCase {
    private let framePeriod = FramePacer.framePeriodNanos
    private let lowPowerPeriod = FramePacer.framePeriodNanos * 2

    func testPacingModeSelectsBatchingOnlyInLowPowerWithoutLiveInput() {
        XCTAssertEqual(HelperPacingMode(lowPower: false, liveInputActive: false), .fullRate)
        XCTAssertEqual(HelperPacingMode(lowPower: false, liveInputActive: true), .fullRate)
        XCTAssertEqual(HelperPacingMode(lowPower: true, liveInputActive: true), .fullRate)
        XCTAssertEqual(HelperPacingMode(lowPower: true, liveInputActive: false), .lowPowerBatched)

        XCTAssertEqual(HelperPacingMode.fullRate.framesPerWake, 1)
        XCTAssertEqual(HelperPacingMode.lowPowerBatched.framesPerWake, 2)
    }

    func testQoSPhasesMapToExpectedClasses() {
        XCTAssertEqual(HelperQoSPhase.fastForward.qosClass, QOS_CLASS_UTILITY)
        XCTAssertEqual(HelperQoSPhase.playback.qosClass, QOS_CLASS_USER_INITIATED)
        XCTAssertEqual(HelperQoSPhase.liveInput.qosClass, QOS_CLASS_USER_INTERACTIVE)
        XCTAssertEqual(HelperQoSPhase(liveInputActive: false), .playback)
        XCTAssertEqual(HelperQoSPhase(liveInputActive: true), .liveInput)
    }

    func testIndependentPacersCoalesceOntoSharedGrid() {
        let baseSlot: UInt64 = 1_000
        let slotStart = baseSlot * framePeriod

        var helperA = FramePacer()
        var helperB = FramePacer()
        let deadlineA = helperA.nextDeadline(now: slotStart + 1_000, mode: .fullRate)
        let deadlineB = helperB.nextDeadline(now: slotStart + framePeriod - 1_000, mode: .fullRate)
        XCTAssertEqual(deadlineA, (baseSlot + 1) * framePeriod)
        XCTAssertEqual(deadlineA, deadlineB)
        XCTAssertEqual(deadlineA % framePeriod, 0)

        var lowPowerA = FramePacer()
        var lowPowerB = FramePacer()
        let lpStart = 500 * lowPowerPeriod
        let lpDeadlineA = lowPowerA.nextDeadline(now: lpStart + 100, mode: .lowPowerBatched)
        let lpDeadlineB = lowPowerB.nextDeadline(now: lpStart + framePeriod + 500, mode: .lowPowerBatched)
        XCTAssertEqual(lpDeadlineA, 501 * lowPowerPeriod)
        XCTAssertEqual(lpDeadlineA, lpDeadlineB)
        XCTAssertEqual(lpDeadlineA % lowPowerPeriod, 0)
    }

    func testSteadyStateAdvancesWithoutDrift() {
        var pacer = FramePacer()
        let start = 100 * framePeriod + 500
        let d1 = pacer.nextDeadline(now: start, mode: .fullRate)
        XCTAssertEqual(d1, 101 * framePeriod)
        pacer.markWakeCompleted()

        let d2 = pacer.nextDeadline(now: d1 + 250_000, mode: .fullRate)
        XCTAssertEqual(d2, 102 * framePeriod)
        pacer.markWakeCompleted()

        let d3 = pacer.nextDeadline(now: d2 + 1_000_000, mode: .fullRate)
        XCTAssertEqual(d3, 103 * framePeriod)

        var lowPowerPacer = FramePacer()
        let lp1 = lowPowerPacer.nextDeadline(now: 100 * lowPowerPeriod + 500, mode: .lowPowerBatched)
        XCTAssertEqual(lp1, 101 * lowPowerPeriod)
        lowPowerPacer.markWakeCompleted()

        let lp2 = lowPowerPacer.nextDeadline(now: lp1 + 500_000, mode: .lowPowerBatched)
        XCTAssertEqual(lp2, 102 * lowPowerPeriod)
    }

    func testModeSwitchesResnapCleanlyWithoutBurst() {
        var pacer = FramePacer()
        let lp1 = pacer.nextDeadline(now: 50 * lowPowerPeriod + 1_000, mode: .lowPowerBatched)
        XCTAssertEqual(lp1, 51 * lowPowerPeriod)
        pacer.markWakeCompleted()

        let afterLP = lp1 + 500_000
        let full1 = pacer.nextDeadline(now: afterLP, mode: .fullRate)
        XCTAssertEqual(full1, 103 * framePeriod)
        XCTAssertGreaterThan(full1, afterLP)
        XCTAssertLessThanOrEqual(full1 - afterLP, framePeriod)
        pacer.markWakeCompleted()

        let afterFull = full1 + 500_000
        let lp2 = pacer.nextDeadline(now: afterFull, mode: .lowPowerBatched)
        XCTAssertEqual(lp2, 52 * lowPowerPeriod)
        XCTAssertGreaterThan(lp2, afterFull)
        XCTAssertLessThanOrEqual(lp2 - afterFull, lowPowerPeriod)
    }

    func testInterruptedSleepPreservesSlotWhenModeUnchangedAndResnapsWhenModeChanges() {
        var pacer = FramePacer()
        let scheduled = pacer.nextDeadline(now: 10 * lowPowerPeriod + 1_000, mode: .lowPowerBatched)
        XCTAssertEqual(scheduled, 11 * lowPowerPeriod)

        let midSleep = 10 * lowPowerPeriod + 5_000_000
        let sameMode = pacer.nextDeadline(now: midSleep, mode: .lowPowerBatched)
        XCTAssertEqual(sameMode, scheduled)

        let switchedToFull = pacer.nextDeadline(now: midSleep, mode: .fullRate)
        XCTAssertEqual(switchedToFull, 21 * framePeriod)
        XCTAssertLessThan(switchedToFull, scheduled)

        let midFull = 20 * framePeriod + 8_000_000
        let stillFull = pacer.nextDeadline(now: midFull, mode: .fullRate)
        XCTAssertEqual(stillFull, 21 * framePeriod)
    }

    func testResetAndStallResnapWithoutBurst() {
        var pacer = FramePacer()
        let d1 = pacer.nextDeadline(now: 10 * framePeriod + 100, mode: .fullRate)
        XCTAssertEqual(d1, 11 * framePeriod)
        pacer.markWakeCompleted()

        pacer.reset()
        let resumedNow = d1 + 60_000_000_000
        let resumedDeadline = pacer.nextDeadline(now: resumedNow, mode: .fullRate)
        XCTAssertGreaterThan(resumedDeadline, resumedNow)
        XCTAssertLessThanOrEqual(resumedDeadline - resumedNow, framePeriod)
        XCTAssertEqual(resumedDeadline % framePeriod, 0)
        pacer.markWakeCompleted()

        let stalledNow = resumedDeadline + 5 * framePeriod + 123
        let recoveredDeadline = pacer.nextDeadline(now: stalledNow, mode: .fullRate)
        XCTAssertGreaterThan(recoveredDeadline, stalledNow)
        XCTAssertLessThanOrEqual(recoveredDeadline - stalledNow, framePeriod)
        XCTAssertEqual(recoveredDeadline % framePeriod, 0)
    }

    func testExactGridBoundaryAdvancesToNextSlot() {
        let exact = 42 * framePeriod
        XCTAssertEqual(
            FramePacer.nextAlignedDeadline(after: exact, mode: .fullRate),
            43 * framePeriod)
        XCTAssertEqual(
            FramePacer.nextAlignedDeadline(after: exact, mode: .lowPowerBatched),
            22 * lowPowerPeriod)
    }

    func testControlStateInterruptsSleepOnModeChangesOnly() {
        let control = ControlState(lowPowerMode: true)
        let initial = control.read()

        control.setPadButtons(0x08)
        XCTAssertEqual(control.read().version, initial.version)
        XCTAssertEqual(control.read().pad, 0x08)

        control.setLowPowerMode(true)
        XCTAssertEqual(control.read().version, initial.version)

        let farDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let woke = expectation(description: "sleep interrupted by takeover")
        var completedDeadline = true
        DispatchQueue.global().async {
            completedDeadline = control.sleepUntil(
                farDeadline, whileVersionIs: initial.version)
            woke.fulfill()
        }

        usleep(10_000)
        control.setTakenOver(true)
        wait(for: [woke], timeout: 1.0)
        XCTAssertFalse(completedDeadline)
        XCTAssertTrue(control.read().takenOver)

        control.setTakenOver(false)
        XCTAssertEqual(control.read().pad, 0)
    }

    func testControlStateWaitUntilRunnableBlocksWhilePaused() {
        let control = ControlState(lowPowerMode: false)
        control.setPaused(true)

        let resumed = expectation(description: "resumed from pause")
        var result: (quit: Bool, resumed: Bool)?
        DispatchQueue.global().async {
            result = control.waitUntilRunnable()
            resumed.fulfill()
        }

        usleep(10_000)
        control.setPaused(false)
        wait(for: [resumed], timeout: 1.0)
        XCTAssertEqual(result?.quit, false)
        XCTAssertEqual(result?.resumed, true)
    }
}

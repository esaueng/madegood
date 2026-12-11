import Foundation
import XCTest

import WaterKit

@testable import MadeGood

@MainActor
final class AnchorGPSWatchdogTests: XCTestCase {
    private static let watchdogStorageKey = "anchorWatch.watchdog"

    func testRapidRearmSchedulesWithoutAnotherFixAndRemovesLateAlarm() async {
        let system = FakeAlarms()
        let started = expectation(description: "first arming passed its request to AlarmKit")
        let rearmed = expectation(description: "latest arming installed its watchdog")
        system.onSchedule = { attempt in
            if attempt == 1 { started.fulfill() } else { rearmed.fulfill() }
        }
        system.holdFirstSchedule = true
        let watchdog = system.makeWatchdog()
        let firstArm = system.wallTime
        watchdog.start()
        let startedResult = await XCTWaiter.fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(startedResult, .completed)

        watchdog.stop()
        watchdog.start()
        watchdog.stop()
        system.advance(by: 2)
        let lastArm = system.wallTime
        watchdog.start()
        system.resumeFirstSchedule()

        let rearmedResult = await XCTWaiter.fulfillment(of: [rearmed], timeout: 5)
        XCTAssertEqual(rearmedResult, .completed)
        XCTAssertEqual(system.attempts.count, 2)
        XCTAssertEqual(system.attempts.first?.deadline.timeIntervalSince(firstArm) ?? 0, 120, accuracy: 1)
        XCTAssertEqual(system.attempts.last?.deadline.timeIntervalSince(lastArm) ?? 0, 120, accuracy: 1)
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(system.pending.values.first, system.attempts.last?.deadline)
        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
    }

    func testRestoreKeepsTheExistingDeadlineAndRenewalLeavesSoundingAlarmAlone() async throws {
        let system = FakeAlarms()
        let started = expectation(description: "initial watchdog scheduled")
        system.onSchedule = { _ in started.fulfill() }
        let first = system.makeWatchdog()
        first.start()
        let startedResult = await XCTWaiter.fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(startedResult, .completed)
        let original = try XCTUnwrap(system.pending.first)

        let read = expectation(description: "restored watchdog read the existing alarm")
        system.onSnapshot = { read.fulfill() }
        let restored = system.makeWatchdog()
        restored.start(restoring: true)
        let readResult = await XCTWaiter.fulfillment(of: [read], timeout: 5)
        XCTAssertEqual(readResult, .completed)
        system.onSnapshot = nil
        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(system.pending[original.key], original.value)

        system.advance(by: 120)
        system.pending.removeValue(forKey: original.key)
        system.sounding = [original.key]
        let renewed = expectation(description: "first usable fix assigned another slot")
        system.onSchedule = { _ in renewed.fulfill() }
        restored.renew(fixAge: 0, assessment: .withinOrUncertain)
        let renewedResult = await XCTWaiter.fulfillment(of: [renewed], timeout: 5)
        XCTAssertEqual(renewedResult, .completed)
        XCTAssertEqual(system.sounding, [original.key])
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertNil(system.pending[original.key])
    }

    func testRestoreWithoutAnExistingAlarmSchedulesWithoutAFix() async {
        let system = FakeAlarms()
        let scheduled = expectation(description: "restore installed the missing watchdog")
        system.onSchedule = { _ in scheduled.fulfill() }
        let watchdog = system.makeWatchdog()
        let restoredAt = system.wallTime
        watchdog.start(restoring: true)

        let scheduledResult = await XCTWaiter.fulfillment(of: [scheduled], timeout: 5)
        XCTAssertEqual(scheduledResult, .completed)
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(system.pending.values.first?.timeIntervalSince(restoredAt) ?? 0, 120, accuracy: 1)
    }

    func testRenewalSchedulesTheReplacementBeforeRemovingTheCurrentAlarm() async throws {
        let system = FakeAlarms()
        let started = expectation(description: "initial watchdog scheduled")
        system.onSchedule = { _ in started.fulfill() }
        let watchdog = system.makeWatchdog()
        watchdog.start()
        let startedResult = await XCTWaiter.fulfillment(of: [started], timeout: 5)
        XCTAssertEqual(startedResult, .completed)
        let original = try XCTUnwrap(system.pending.first)

        let renewed = expectation(description: "first usable fix replaced the initial deadline")
        system.onSchedule = { _ in renewed.fulfill() }
        let removed = expectation(description: "the original watchdog was removed after replacement")
        system.onRemove = { id in
            if id == original.key { removed.fulfill() }
        }
        system.advance(by: 2)
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        let renewedResult = await XCTWaiter.fulfillment(of: [renewed, removed], timeout: 5, enforceOrder: true)
        XCTAssertEqual(renewedResult, .completed)
        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertNil(system.pending[original.key])
    }

    func testFirstScheduleRetriesWithoutFixAndReportsMissingCoverage() async {
        let system = FakeAlarms()
        system.failScheduleAttempts = [1, 2]
        let watchdog = system.makeWatchdog(retryDelay: .milliseconds(100))
        let failed = expectation(description: "initial AlarmKit schedule failed")
        let installed = expectation(description: "retry installed the watchdog without GPS")
        system.onSchedule = { attempt in
            if attempt == 1 { failed.fulfill() }
            if attempt == 3 { installed.fulfill() }
        }

        watchdog.start()
        XCTAssertFalse(watchdog.hasSystemAlarm)
        await waitFor(failed)
        XCTAssertFalse(watchdog.hasSystemAlarm)
        XCTAssertTrue(system.pending.isEmpty)

        await waitFor(installed)
        XCTAssertEqual(system.attempts.count, 3)
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertTrue(watchdog.hasSystemAlarm)
    }

    func testReconcileReinstallsExternallyRemovedAlarmAtOriginalDeadline() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.first)

        system.pending.removeAll()
        system.advance(by: 40)
        let restored = expectation(description: "foreground or authorization restored coverage")
        system.onSchedule = { _ in restored.fulfill() }
        watchdog.reconcile()
        await waitFor(restored)

        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(system.pending.values.first, original.value)
        XCTAssertTrue(watchdog.hasSystemAlarm)
    }

    func testAlarmUpdatesRestoreCoverageWithoutGPSAndShowWhenItIsMissing() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog(retryDelay: .milliseconds(100))
        let observer = Task { await watchdog.observeAlarmChanges() }
        defer { observer.cancel() }
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.values.first)

        let failedReplacement = expectation(description: "alarm update attempted replacement")
        let restored = expectation(description: "retry restored coverage")
        system.failScheduleAttempts = [2]
        system.onSchedule = { attempt in
            XCTAssertFalse(watchdog.hasSystemAlarm)
            if attempt == 2 {
                failedReplacement.fulfill()
            } else if attempt == 3 {
                restored.fulfill()
            }
        }
        system.pending.removeAll()
        system.emitChange()

        await waitFor(failedReplacement)
        await waitFor(restored)
        XCTAssertTrue(watchdog.hasSystemAlarm)
        XCTAssertEqual(Array(system.pending.values), [original])
    }

    func testActiveTimerRecoversWhenAnAlarmUpdateIsMissed() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog(checkInterval: .milliseconds(25))
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        watchdog.setActive(true)
        defer { watchdog.setActive(false) }
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.values.first)

        let restored = expectation(description: "periodic check restored coverage")
        system.onSchedule = { _ in restored.fulfill() }
        system.pending.removeAll()
        await waitFor(restored)

        XCTAssertTrue(watchdog.hasSystemAlarm)
        XCTAssertEqual(Array(system.pending.values), [original])
    }

    func testDisarmRetriesCancellationOfAnAlarmThatCompletesLate() async {
        let system = FakeAlarms()
        system.holdFirstSchedule = true
        system.removeFailures = 1
        let watchdog = system.makeWatchdog()
        let started = expectation(description: "schedule is in flight")
        system.onSchedule = { _ in started.fulfill() }
        watchdog.start()
        await waitFor(started)

        let removed = expectation(description: "late alarm was removed after cancellation failed")
        system.onRemove = { _ in removed.fulfill() }
        watchdog.stop()
        system.resumeFirstSchedule()
        await waitFor(removed)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(system.failedRemovals, 1)
        XCTAssertTrue(system.pending.isEmpty)
        XCTAssertFalse(watchdog.hasSystemAlarm)
    }

    func testRearmKeepsLateAlarmUntilReplacementThenRetriesCancellation() async {
        let system = FakeAlarms()
        system.holdFirstSchedule = true
        system.removeFailures = 1
        let watchdog = system.makeWatchdog()
        let started = expectation(description: "schedule is in flight")
        system.onSchedule = { _ in started.fulfill() }
        watchdog.start()
        await waitFor(started)

        let removed = expectation(description: "old generation removed after installing the replacement")
        system.onSchedule = nil
        system.onRemove = { _ in removed.fulfill() }
        watchdog.stop()
        system.advance(by: 10)
        watchdog.start()
        system.resumeFirstSchedule()
        await waitFor(removed)

        XCTAssertEqual(system.failedRemovals, 1)
        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testSystemStopSnoozesWithoutRealertingAfterOneSecond() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let observer = Task { await watchdog.observeAlarmChanges() }
        defer { observer.cancel() }
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let id = try XCTUnwrap(system.pending.keys.first)

        system.advance(by: 120)
        system.fire(id)
        system.emitChange()
        // The actual snapshot may already show the one-shot removed by Stop.
        system.sounding.remove(id)
        system.emitChange()
        let snoozed = expectation(description: "Stop installs a two-minute snooze")
        system.onSchedule = { _ in snoozed.fulfill() }
        await waitFor(snoozed)

        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
        XCTAssertTrue(system.stoppedByApp.isEmpty)
        system.advance(by: 1)
        XCTAssertEqual(system.pending.values.first?.timeIntervalSince(system.wallTime), 119)
    }

    func testSystemStopActionRecoversSnoozeAfterRelaunchAndClockRollback() async throws {
        let system = FakeAlarms()
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let installed = expectation(description: "watchdog checkpoint saved")
        system.onSchedule = { _ in installed.fulfill() }
        system.makeWatchdog(defaults: defaults).start()
        await waitFor(installed)
        let id = try XCTUnwrap(system.pending.keys.first)

        system.advance(by: 120)
        system.pending.removeAll()
        system.wallTime.addTimeInterval(-3_600)
        system.onSchedule = nil
        let restored = system.makeWatchdog(defaults: defaults)
        restored.start(restoring: true)
        await restored.reconcileAfterSystemStop(id: id)

        XCTAssertEqual(system.attempts.count, 2)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
        XCTAssertTrue(system.stoppedByApp.isEmpty)
    }

    func testRelaunchKeepsInterruptedFirstInstallAndSnoozesWhenStopped() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        let first = original.makeWatchdog(defaults: defaults)
        let system = try await captureInterruptedInstall(in: original, defaults: defaults) { first.start() }
        let alarm = try XCTUnwrap(system.pending.first)

        let restored = system.makeWatchdog(defaults: defaults)
        let read = expectation(description: "relaunch sees the pending alarm")
        system.onSnapshot = {
            system.onSnapshot = nil
            read.fulfill()
        }
        restored.start(restoring: true)
        await waitFor(read)
        XCTAssertTrue(system.attempts.isEmpty)
        XCTAssertEqual(system.pending, [alarm.key: alarm.value])

        system.advance(by: 120)
        system.fire(alarm.key)
        system.sounding.remove(alarm.key)
        await restored.reconcileAfterSystemStop(id: alarm.key)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testLockScreenStopOnRelaunchSnoozesInterruptedFirstInstall() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        let first = original.makeWatchdog(defaults: defaults)
        let system = try await captureInterruptedInstall(in: original, defaults: defaults) { first.start() }
        let id = try XCTUnwrap(system.pending.keys.first)

        system.advance(by: 120)
        system.fire(id)
        system.sounding.remove(id)
        system.wallTime.addTimeInterval(-3_600)
        let restored = system.makeWatchdog(defaults: defaults)
        restored.start(restoring: true)
        await restored.reconcileAfterSystemStop(id: id)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testObservedStopSnoozesInterruptedInstallBeforeSnapshotCanSeeIt() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        let first = original.makeWatchdog(defaults: defaults)
        let system = try await captureInterruptedInstall(in: original, defaults: defaults) { first.start() }
        let id = try XCTUnwrap(system.pending.keys.first)

        system.advance(by: 120)
        system.fire(id)
        system.snapshotFailures = 1
        let restored = system.makeWatchdog(defaults: defaults, retryDelay: .seconds(60))
        let snoozed = expectation(description: "the observed Stop installed a snooze")
        system.onSchedule = { _ in snoozed.fulfill() }
        restored.start(restoring: true)
        let observer = Task {
            await restored.observeAlarmChanges { snapshot in
                if snapshot.sounding.contains(id) {
                    system.sounding.remove(id)
                    system.snapshotFailures = 0
                    restored.reconcile()
                }
            }
        }
        defer { observer.cancel() }
        system.emitChange()
        await waitFor(snoozed)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testRelaunchDuringRenewalSnoozesReplacementButNotPreviousAlarm() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        let first = original.makeWatchdog(defaults: defaults)
        let initial = expectation(description: "initial alarm installed and recorded")
        original.onSchedule = { _ in initial.fulfill() }
        first.start()
        await waitFor(initial)
        let old = try XCTUnwrap(original.pending.keys.first)

        original.advance(by: 112)
        let system = try await captureInterruptedInstall(in: original, defaults: defaults) {
            first.renew(fixAge: 0, assessment: .withinOrUncertain)
        }
        XCTAssertEqual(system.pending.count, 2)
        let replacement = try XCTUnwrap(system.pending.first { $0.key != old })
        system.advance(by: 8)
        system.fire(old)
        system.sounding.remove(old)
        let restored = system.makeWatchdog(defaults: defaults)
        restored.start(restoring: true)
        await restored.reconcileAfterSystemStop(id: old)
        XCTAssertTrue(system.attempts.isEmpty)
        XCTAssertEqual(system.pending, [replacement.key: replacement.value])

        system.advance(by: replacement.value.timeIntervalSince(system.wallTime))
        system.fire(replacement.key)
        system.sounding.remove(replacement.key)
        await restored.reconcileAfterSystemStop(id: replacement.key)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testRelaunchDuringRenewalKeepsPreviousOwnerIfReplacementIsMissing() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        let first = original.makeWatchdog(defaults: defaults, retryDelay: .seconds(60))
        defer { first.stop() }
        let initial = expectation(description: "initial alarm installed and recorded")
        original.onSchedule = { _ in initial.fulfill() }
        first.start()
        await waitFor(initial)
        let old = try XCTUnwrap(original.pending.keys.first)

        original.advance(by: 112)
        original.failScheduleAttempts = [2]
        let system = try await captureInterruptedInstall(in: original, defaults: defaults) {
            first.renew(fixAge: 0, assessment: .withinOrUncertain)
        }
        XCTAssertEqual(Set(system.pending.keys), [old])
        system.advance(by: 8)
        system.fire(old)
        system.sounding.remove(old)
        let restored = system.makeWatchdog(defaults: defaults)
        restored.start(restoring: true)
        await restored.reconcileAfterSystemStop(id: old)

        XCTAssertEqual(system.attempts.count, 1)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(120)])
    }

    func testRearmClearsInterruptedInstallBeforeNewAlarmIsScheduled() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = FakeAlarms()
        original.holdSchedule = 1
        let first = original.makeWatchdog(defaults: defaults)
        defer {
            first.stop()
            original.resumeSchedule()
        }
        let installed = expectation(description: "old alarm is installed but schedule has not returned")
        original.onSchedule = { _ in installed.fulfill() }
        first.start()
        await waitFor(installed)
        original.onSchedule = nil
        let old = try XCTUnwrap(original.pending.keys.first)

        original.advance(by: 112)
        first.stop()
        XCTAssertNotNil(original.pending[old])
        first.start()
        let deadline = original.wallTime.addingTimeInterval(120)
        XCTAssertEqual(original.attempts.count, 1)
        // The old alarm fires and is stopped before the new arming can install its backup.
        original.advance(by: 8)
        original.fire(old)
        original.sounding.remove(old)
        let restored = original.makeWatchdog(defaults: defaults)
        restored.start(restoring: true)
        await restored.reconcileAfterSystemStop(id: old)

        XCTAssertEqual(original.attempts.count, 2)
        XCTAssertEqual(Array(original.pending.values), [deadline])
    }

    func testTimerReinstallsAnOverdueAlarmThatDisappearedWithoutAlerting() async {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog(checkInterval: .milliseconds(25))
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        watchdog.setActive(true)
        defer { watchdog.setActive(false) }
        await waitFor(initial)

        system.advance(by: 121)
        system.pending.removeAll()
        let reinstalled = expectation(description: "periodic check restored overdue alarm")
        system.onSchedule = { _ in reinstalled.fulfill() }
        await waitFor(reinstalled)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(1)])
    }

    func testSnapshotFailureAndOldAlarmRingingDuringRenewalKeepBothAlarms() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.keys.first)
        system.advance(by: 119.75)
        system.snapshotFailures = 1
        system.holdSchedule = 2

        let replacing = expectation(description: "replacement installed before returning")
        system.onSchedule = { _ in replacing.fulfill() }
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        await waitFor(replacing)
        system.advance(by: 0.25)
        system.fire(original)
        let read = expectation(description: "reconciled both alarms after renewal")
        system.onSnapshot = { read.fulfill() }
        system.resumeSchedule()
        await waitFor(read)
        system.onSnapshot = nil

        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(system.sounding, [original])
        XCTAssertTrue(watchdog.hasSoundingAlarm)
        XCTAssertFalse(system.cancelAttempts.contains(original))
        XCTAssertTrue(system.stoppedByApp.isEmpty)

        let replacement = system.pending
        let stopped = expectation(description: "in-app Stop reconciles the superseded alarm")
        watchdog.stopSoundingAlarms()
        system.onSnapshot = {
            system.onSnapshot = nil
            stopped.fulfill()
        }
        await waitFor(stopped)
        XCTAssertEqual(system.stoppedByApp, [original])
        XCTAssertTrue(system.sounding.isEmpty)
        XCTAssertEqual(system.pending, replacement)
        XCTAssertEqual(system.attempts.count, 2)
    }

    func testInAppStopOfPreviousArmingPreservesRearmedDeadline() async throws {
        try await checkStopOfPreviousArming(useSystemStop: false)
    }

    func testSystemStopOfPreviousArmingPreservesRearmedDeadlineAfterRestore() async throws {
        try await checkStopOfPreviousArming(useSystemStop: true)
    }

    private func checkStopOfPreviousArming(useSystemStop: Bool) async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("""
            {"point":{"latitude":0,"longitude":0},"radius":10,
             "confirmedOutside":true,"alertPending":true}
            """.utf8), forKey: "anchorWatch.configuration")
        let drift = FakeAlarms()
        drift.sounding = [AnchorWatch.soundID]
        let gps = FakeAlarms()
        let watchdog = gps.makeWatchdog(defaults: defaults)
        let watch = AnchorWatch(
            system: drift.driver, clock: { .init(uptime: gps.uptime, wallTime: gps.wallTime) },
            defaults: defaults, gpsWatchdog: watchdog)
        let armed = expectation(description: "GPS backup scheduled")
        gps.onSchedule = { _ in armed.fulfill() }
        watchdog.start()
        await waitFor(armed)
        let old = try XCTUnwrap(gps.pending.keys.first)

        let driftSnoozed = expectation(description: "drift Stop schedules a re-alert")
        drift.onSchedule = { _ in driftSnoozed.fulfill() }
        watch.stopDriftAlarm()
        await waitFor(driftSnoozed)

        gps.advance(by: 112)
        watch.disarm()
        XCTAssertNotNil(gps.pending[old])
        let deadline = gps.wallTime.addingTimeInterval(120)
        let rearmed = expectation(description: "re-arm installed a GPS backup without fixes")
        gps.onSchedule = { _ in rearmed.fulfill() }
        watchdog.start()
        await waitFor(rearmed)
        let current = try XCTUnwrap(gps.pending.first { $0.key != old })
        XCTAssertEqual(current.value, deadline)

        gps.advance(by: 8)
        gps.fire(old)
        gps.advance(by: 52)
        gps.onSchedule = nil
        if useSystemStop {
            let restored = gps.makeWatchdog(defaults: defaults)
            restored.start(restoring: true)
            gps.sounding.remove(old)
            await restored.reconcileAfterSystemStop(id: old)
        } else {
            watch.stopGPSLossAlarm()
            let reconciled = expectation(description: "in-app Stop reconciles the old backup")
            gps.onSnapshot = {
                gps.onSnapshot = nil
                reconciled.fulfill()
            }
            await waitFor(reconciled)
            XCTAssertEqual(gps.stoppedByApp, [old])
        }
        XCTAssertTrue(gps.sounding.isEmpty)
        XCTAssertEqual(gps.pending, [current.key: deadline])
        XCTAssertEqual(gps.attempts.count, 2)
    }

    /// Spoken cues stay quiet for the GPS-loss alarm as for drift (#247 review).
    func testASoundingGPSLossAlarmOwnsTheAudio() async throws {
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let drift = FakeAlarms()
        let gps = FakeAlarms()
        let watchdog = gps.makeWatchdog(defaults: defaults)
        let watch = AnchorWatch(
            system: drift.driver, clock: { .init(uptime: gps.uptime, wallTime: gps.wallTime) },
            defaults: defaults, gpsWatchdog: watchdog)
        let armed = expectation(description: "GPS backup scheduled")
        gps.onSchedule = { _ in armed.fulfill() }
        watchdog.start()
        await waitFor(armed)
        gps.onSchedule = nil
        XCTAssertFalse(watch.ownsAudio)

        let id = try XCTUnwrap(gps.pending.keys.first)
        gps.advance(by: 121)
        gps.fire(id)
        let read = expectation(description: "watchdog saw the sounding alarm")
        gps.onSnapshot = {
            gps.onSnapshot = nil
            read.fulfill()
        }
        watchdog.reconcile()
        await waitFor(read)

        XCTAssertTrue(watch.gpsLossSounding)
        XCTAssertFalse(watch.isAlarming)
        XCTAssertTrue(watch.ownsAudio)
        watchdog.stop()
    }

    func testAlarmRingingBeforeScheduleReturnsSurvivesGoodFixAndDisarm() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)

        // A rollback makes the existing fixed alarm too late. The replacement
        // is due now, and AlarmKit can start ringing before schedule returns.
        system.advance(by: 121)
        system.wallTime.addTimeInterval(-3_600)
        system.holdSchedule = 2
        let imminent = expectation(description: "overdue alarm installed")
        system.onSchedule = { _ in imminent.fulfill() }
        watchdog.reconcile()
        await waitFor(imminent)
        let alarming = try XCTUnwrap(system.attempts.last?.id)
        system.advance(by: 1)
        system.fire(alarming)
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        let renewed = expectation(description: "good fix installed a fresh backup")
        system.onSchedule = { _ in renewed.fulfill() }
        system.resumeSchedule()
        await waitFor(renewed)

        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(system.sounding, [alarming])
        XCTAssertTrue(watchdog.hasSoundingAlarm)
        watchdog.stop()
        XCTAssertEqual(system.sounding, [alarming])
        XCTAssertTrue(system.pending.isEmpty)
        XCTAssertFalse(system.cancelAttempts.contains(alarming))
        XCTAssertTrue(system.stoppedByApp.isEmpty)
        XCTAssertTrue(watchdog.hasSoundingAlarm)
        watchdog.stopSoundingAlarms()
        XCTAssertTrue(system.sounding.isEmpty)
        XCTAssertEqual(system.stoppedByApp, [alarming])
    }

    func testRenewalCancellationFailureKeepsReplacementAndRetriesCleanup() async {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let started = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in started.fulfill() }
        watchdog.start()
        await waitFor(started)

        system.advance(by: 10)
        system.removeFailures = 1
        let removed = expectation(description: "old fallback removed on retry")
        system.onRemove = { _ in removed.fulfill() }
        system.onSchedule = nil
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        await waitFor(removed)

        XCTAssertEqual(system.failedRemovals, 1)
        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(150)])
    }

    func testClockRollbackReprojectsMonotonicDeadlineWithoutAUsableFix() async {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)

        // A time-zone-only event leaves both UTC and elapsed time in agreement.
        system.advance(by: 20)
        let checked = expectation(description: "time-zone change reconciled")
        system.onSnapshot = { checked.fulfill() }
        watchdog.reconcile()
        await waitFor(checked)
        system.onSnapshot = nil
        XCTAssertEqual(system.attempts.count, 1)

        system.wallTime.addTimeInterval(-3_600)
        let corrected = expectation(description: "wall date shifted back with clock")
        system.onSchedule = { _ in corrected.fulfill() }
        watchdog.reconcile()
        await waitFor(corrected)
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(100)])
    }

    func testRelaunchAfterRollbackUsesPersistedElapsedDeadline() async throws {
        let system = FakeAlarms()
        let suite = "AnchorGPSWatchdogTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        system.makeWatchdog(defaults: defaults).start()
        await waitFor(initial)

        system.advance(by: 130)
        system.wallTime.addTimeInterval(-3_600)
        let restored = system.makeWatchdog(defaults: defaults)
        let corrected = expectation(description: "overdue restored watchdog scheduled immediately")
        system.onSchedule = { _ in corrected.fulfill() }
        restored.start(restoring: true)
        await waitFor(corrected)

        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(1)])
        XCTAssertTrue(restored.hasSystemAlarm)
    }

    func testRenewalAndDisarmNeverIssueCancelWithinTenSeconds() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.keys.first)

        system.advance(by: 110)
        let replacing = expectation(description: "replacement installed")
        system.onSchedule = { _ in replacing.fulfill() }
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        await waitFor(replacing)

        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertFalse(system.cancelAttempts.contains(original))
        XCTAssertNotNil(system.pending[original])
        watchdog.stop()
        XCTAssertFalse(system.cancelAttempts.contains(original))
        XCTAssertEqual(Set(system.pending.keys), [original])
    }

    /// Review finding 3: AlarmKit has no atomic check-and-cancel. A cancel checked 11 s
    /// before the alarm was due, then delayed 12 s by iOS, measures as late.
    func testACancelThatLandsAfterTheDeadlineIsReportedLate() throws {
        let wall = Date(timeIntervalSince1970: 10_000)
        var monotonic = 500.0
        var cancelled = false
        let late = guardedAnchorCancel(
            deadline: wall.addingTimeInterval(11), checkedAt: (monotonic, wall), monotonicNow: { monotonic },
            wallClock: { wall },
            cancel: {
                monotonic += 12
                cancelled = true
            })
        XCTAssertTrue(cancelled)
        XCTAssertEqual(late, .cancelledLate)

        let prompt = guardedAnchorCancel(
            deadline: wall.addingTimeInterval(11), checkedAt: (monotonic, wall), monotonicNow: { monotonic },
            wallClock: { wall }, cancel: {})
        XCTAssertEqual(prompt, .cancelled)
        var touched = false
        let tooClose = guardedAnchorCancel(
            deadline: wall.addingTimeInterval(10), checkedAt: (monotonic, wall), monotonicNow: { monotonic },
            wallClock: { wall }, cancel: { touched = true })
        XCTAssertEqual(tooClose, .notCancelled)
        XCTAssertFalse(touched)
    }

    /// Review re-check: a 12 s suspension while AlarmKit's state was read, with the
    /// alarm 11 s from due, leaves the alarm alone, whether the wall clock ran on or was
    /// corrected back by the same 12 s (re-check 3) so only the monotonic clock shows it.
    func testASuspensionBeforeTheGuardIsMeasured() {
        let checked = Date(timeIntervalSince1970: 10_000)
        for wallAtGuard in [checked.addingTimeInterval(12), checked] {
            var touched = false
            let result = guardedAnchorCancel(
                deadline: checked.addingTimeInterval(11), checkedAt: (500, checked), monotonicNow: { 512 },
                wallClock: { wallAtGuard }, cancel: { touched = true })
            XCTAssertEqual(result, .notCancelled, "wall clock at the guard: \(wallAtGuard)")
            XCTAssertFalse(touched)
        }
    }

    /// Review re-check 2: time spent reading AlarmKit's state counts once. An alarm 25 s
    /// out with an 8 s state read still has 17 s, so the obsolete alarm is canceled; one
    /// 30 s out with an 8 s read and a 13 s cancel finishes 9 s early, so it is not late.
    func testTimeBeforeTheGuardIsNotCountedTwice() {
        let checked = Date(timeIntervalSince1970: 10_000)
        var wall = checked.addingTimeInterval(8)
        var monotonic = 508.0
        let cancelled = guardedAnchorCancel(
            deadline: checked.addingTimeInterval(25), checkedAt: (500, checked), monotonicNow: { monotonic },
            wallClock: { wall }, cancel: {})
        XCTAssertEqual(cancelled, .cancelled)

        let slow = guardedAnchorCancel(
            deadline: checked.addingTimeInterval(30), checkedAt: (500, checked), monotonicNow: { monotonic },
            wallClock: { wall },
            cancel: {
                wall = wall.addingTimeInterval(13)
                monotonic += 13
            })
        XCTAssertEqual(slow, .cancelled)
    }

    /// Review re-check: AlarmKit fires by the wall clock. A forward clock correction of
    /// 98 s while the app was suspended 3 s in the cancel of an alarm 100 s from due
    /// puts the cancel past the deadline; the monotonic clock alone misses it.
    func testAForwardClockCorrectionDuringTheCancelIsReportedLate() {
        let wall = Date(timeIntervalSince1970: 10_000)
        var now = wall
        var monotonic = 500.0
        let result = guardedAnchorCancel(
            deadline: wall.addingTimeInterval(100), checkedAt: (monotonic, wall), monotonicNow: { monotonic },
            wallClock: { now },
            cancel: {
                now = now.addingTimeInterval(98 + 3)
                monotonic += 3
            })
        XCTAssertEqual(result, .cancelledLate)
    }

    /// Review re-check 4: the wall clock corrected forward 89 s during the state read
    /// (the alarm 11 s from due at the guard), the app suspended 12 s in the cancel while
    /// the alarm started ringing, then the wall clock corrected back 11 s. Measured from
    /// the guard's own reading, the cancel landed 2 s after the alarm was due.
    func testOpposingClockCorrectionsAroundTheCancelAreReportedLate() {
        var wall = Date(timeIntervalSince1970: 10_089)
        var monotonic = 501.0
        let result = guardedAnchorCancel(
            deadline: Date(timeIntervalSince1970: 10_100), checkedAt: (500, Date(timeIntervalSince1970: 10_000)),
            monotonicNow: { monotonic }, wallClock: { wall },
            cancel: {
                monotonic = 514
                wall = Date(timeIntervalSince1970: 10_090)
            })
        XCTAssertEqual(result, .cancelledLate)
    }

    /// Review finding 3: when the old backup's cancel lands late (it may already have
    /// been ringing), the watchdog sounds the backup again at once instead of leaving it
    /// silenced; Stop then snoozes it as usual.
    func testALateCancelDuringRenewalSoundsTheBackupAgain() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.keys.first)
        let originalDeadline = try XCTUnwrap(system.pending[original])
        system.cancelLate = [original]

        system.advance(by: 20)
        let realert = expectation(description: "backup sounded again after the late cancel")
        realert.assertForOverFulfill = false
        system.onSchedule = { attempt in
            if attempt == 3 { realert.fulfill() }
        }
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        await waitFor(realert)

        XCTAssertTrue(system.cancelAttempts.contains(original))
        // The freed slot may carry the new alarm; the original deadline is gone.
        XCTAssertFalse(system.pending.values.contains(originalDeadline))
        let last = try XCTUnwrap(system.attempts.last)
        XCTAssertEqual(last.deadline.timeIntervalSince(system.wallTime), 1, accuracy: 0.5)
    }

    func testALateCancelAfterDisarmDoesNotSoundAgain() async throws {
        let system = FakeAlarms()
        let watchdog = system.makeWatchdog()
        let initial = expectation(description: "initial watchdog installed")
        system.onSchedule = { _ in initial.fulfill() }
        watchdog.start()
        await waitFor(initial)
        let original = try XCTUnwrap(system.pending.keys.first)
        system.cancelLate = [original]
        system.onSchedule = nil

        system.advance(by: 20)
        // Review of #304 at 4e19165 (AnchorGPSWatchdog.swift:195/318): disarm cleared the
        // request before it canceled, so a backup that rang as it was canceled late fired
        // no safety event, and a recording kept announcing records.
        let recorder = recording()
        watchdog.stop()
        XCTAssertTrue(system.pending.isEmpty)
        XCTAssertTrue(recorder.safetyLatched, "it may have rung")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(system.attempts.count, 1)
    }

    /// An iPhone sailing recording through the recorder's own paths, record alert on, its
    /// latch clear unless the anchor watch silences it from the start.
    private func recording() -> SessionRecorder {
        let recorder = SessionRecorder()
        recorder.startForTesting(
            sport: .sailing, settings: .standard(for: .sailing), records: { [.longestTime: 9.5] }, haptic: { _ in })
        return recorder
    }

    /// Review of #304 at 4e19165 (AnchorGPSWatchdog.swift:222): the GPS backup could ring
    /// before the watchdog's update saw it, and a fix in that gap announced a record. The
    /// owner's rule: no record alert on an iPhone recording while its anchor watch is armed.
    func testArmingTheAnchorWatchMidRecordingLatchesAtOnce() throws {
        let (watch, _) = try driftWatch(nil)
        let saved = SafetyEvents.isAnchorActive
        SafetyEvents.isAnchorActive = { watch.silencesRecordAlerts }
        defer { SafetyEvents.isAnchorActive = saved }
        let recorder = recording()
        XCTAssertFalse(recorder.safetyLatched)
        let point = try XCTUnwrap(AnchorAlarm.Point(latitude: 0, longitude: 0))
        watch.begin(try XCTUnwrap(AnchorAlarm(anchor: point, radius: 30)), at: point, radius: 30)
        XCTAssertTrue(recorder.safetyLatched, "at once, before any alarm")
        XCTAssertFalse(watch.ownsAudio)
        watch.disarm()
        XCTAssertTrue(recorder.safetyLatched, "for the rest of the recording")
    }

    func testARecordingStartedWhileTheAnchorWatchIsArmedStartsLatched() throws {
        let (watch, _) = try driftWatch(#""confirmedOutside":false,"alertPending":false"#)
        XCTAssertNotNil(watch.watch)
        XCTAssertFalse(watch.ownsAudio, "armed, no alarm")
        let saved = SafetyEvents.isAnchorActive
        SafetyEvents.isAnchorActive = { watch.silencesRecordAlerts }
        defer { SafetyEvents.isAnchorActive = saved }
        let recorder = recording()
        XCTAssertTrue(recorder.safetyLatched)
        var metrics = SessionEngine(sport: .sailing).snapshot
        metrics.elapsed = 20
        metrics.movingTime = 20
        metrics.settled = SettledTotals(through: 20, movingTime: 20, distance: 0)
        recorder.judgeAlerts(metrics)
        XCTAssertNil(recorder.personalRecordAlert)
    }

    /// Review of #304 at f0b0959 (AnchorWatch.swift:129, AnchorGPSWatchdog.swift:309): a
    /// disarm with the GPS backup under 10 s from due leaves it scheduled (too close to
    /// cancel safely), and a recording started then started unlatched. Any anchor alarm
    /// still scheduled, due or sounding now silences record alerts.
    func testARecordingStartedAfterADisarmLeavesTheBackupDueStartsLatched() async throws {
        let suite = "AnchorDriftAlarmTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let drift = FakeAlarms()
        let gps = FakeAlarms()
        let watch = AnchorWatch(
            system: drift.driver, clock: { .init(uptime: gps.uptime, wallTime: gps.wallTime) },
            defaults: defaults, gpsWatchdog: gps.makeWatchdog())
        let saved = SafetyEvents.isAnchorActive
        SafetyEvents.isAnchorActive = { watch.silencesRecordAlerts }
        defer { SafetyEvents.isAnchorActive = saved }
        let installed = expectation(description: "GPS backup scheduled")
        gps.onSchedule = { _ in installed.fulfill() }
        let point = try XCTUnwrap(AnchorAlarm.Point(latitude: 0, longitude: 0))
        watch.begin(try XCTUnwrap(AnchorAlarm(anchor: point, radius: 30)), at: point, radius: 30)
        await waitFor(installed)
        gps.onSchedule = nil
        let backup = try XCTUnwrap(gps.pending.first)
        // Disarmed 5 s before the backup is due: too close to cancel, so it stays scheduled.
        gps.advance(by: backup.value.timeIntervalSince(gps.wallTime) - 5)
        watch.disarm()
        XCTAssertNil(watch.watch)
        XCTAssertEqual(gps.pending[backup.key], backup.value, "left to ring")
        XCTAssertFalse(watch.ownsAudio, "not sounding yet")

        let recorder = recording()
        XCTAssertTrue(recorder.safetyLatched, "the backup can ring at any moment")
    }

    /// Review of #304 at f0b0959 (AnchorWatch.swift:477): the drift alarm's late cancels
    /// fired one safety event after the loop, so a late first cancel followed by a second
    /// that threw fired none. Each late cancel fires at once, and so does a cancel that
    /// throws (the alarm's state is unknown).
    func testALateDriftCancelThenAThrowingOneFiresForBoth() throws {
        let (watch, system) = try driftWatch(#""confirmedOutside":false,"alertPending":false"#)
        XCTAssertNotNil(watch.watch)
        let second = try XCTUnwrap(UUID(uuidString: "837294E8-DBFD-4775-A1CE-86CF282A85DD"))
        system.pending = [
            AnchorWatch.soundID: system.wallTime.addingTimeInterval(60),
            second: system.wallTime.addingTimeInterval(90),
        ]
        system.cancelLate = [AnchorWatch.soundID, second]
        // The first cancel lands late; the next one throws.
        system.onRemove = { _ in system.removeFailures = 1 }
        let before = SafetyEvents.count
        watch.reconcileSound()
        XCTAssertEqual(system.failedRemovals, 1, "one cancel landed, the other threw")
        XCTAssertEqual(system.pending.count, 1)
        XCTAssertEqual(SafetyEvents.count, before + 2, "the late cancel, then the throw")
    }

    func testDriftSnoozeReprojectsAfterRollbackAndOverlappingFix() async throws {
        let system = FakeAlarms()
        let suite = "AnchorDriftAlarmTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Restore a watch whose three outside fixes already confirmed drift.
        let saved = Data("""
            {"point":{"latitude":0,"longitude":0},"radius":10,
             "confirmedOutside":true,"alertPending":true}
            """.utf8)
        defaults.set(saved, forKey: "anchorWatch.configuration")
        system.sounding = [AnchorWatch.soundID]
        let gpsSystem = FakeAlarms()
        let gpsWatchdog = gpsSystem.makeWatchdog()
        let backup = expectation(description: "GPS backup scheduled")
        gpsSystem.onSchedule = { _ in backup.fulfill() }
        gpsWatchdog.start()
        await waitFor(backup)
        gpsSystem.onSchedule = nil
        let watch = AnchorWatch(
            system: system.driver, clock: { .init(uptime: system.uptime, wallTime: system.wallTime) },
            defaults: defaults, gpsWatchdog: gpsWatchdog)

        let snoozed = expectation(description: "user Stop installed a drift snooze")
        system.onSchedule = { _ in snoozed.fulfill() }
        watch.stopDriftAlarm()
        await waitFor(snoozed)
        let original = try XCTUnwrap(system.pending.first)
        XCTAssertEqual(original.value, system.wallTime.addingTimeInterval(120))

        system.advance(by: 20)
        system.wallTime.addTimeInterval(-3_600)
        gpsSystem.advance(by: 20)
        let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: 12)
        watch.ingest(
            point: try XCTUnwrap(AnchorAlarm.Point(latitude: point.lat, longitude: point.lon)),
            accuracy: 5, measuredAt: .now)
        XCTAssertEqual(watch.watch?.isDrifting, true)
        let corrected = expectation(description: "clock change installed corrected drift deadline")
        system.onSchedule = { _ in corrected.fulfill() }
        watch.reconcileSound()
        await waitFor(corrected)

        XCTAssertEqual(system.pendingAtSchedule, [0, 1])
        XCTAssertEqual(Array(system.pending.values), [system.wallTime.addingTimeInterval(100)])
        XCTAssertEqual(system.stoppedByApp, [AnchorWatch.soundID])
        XCTAssertEqual(gpsSystem.attempts.count, 1, "An overlapping fix must leave the GPS fallback due")

        watch.ingest(point: try XCTUnwrap(AnchorAlarm.Point(latitude: 0, longitude: 0)), accuracy: 5, measuredAt: .now)
        XCTAssertEqual(watch.watch?.isDrifting, false)
        XCTAssertTrue(system.pending.isEmpty)
    }

    /// Review finding 3, drift side: a confidently inside fix cancels the snoozed drift
    /// re-alert; if that cancel lands late, the drift alarm sounds again rather than
    /// being silenced as it started ringing.
    func testALateDriftCancelSoundsTheDriftAlarmAgain() async throws {
        let system = FakeAlarms()
        let suite = "AnchorDriftAlarmTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = Data("""
            {"point":{"latitude":0,"longitude":0},"radius":10,
             "confirmedOutside":true,"alertPending":true}
            """.utf8)
        defaults.set(saved, forKey: "anchorWatch.configuration")
        system.sounding = [AnchorWatch.soundID]
        let gpsWatchdog = FakeAlarms().makeWatchdog()
        let watch = AnchorWatch(
            system: system.driver, clock: { .init(uptime: system.uptime, wallTime: system.wallTime) },
            defaults: defaults, gpsWatchdog: gpsWatchdog)

        let snoozed = expectation(description: "user Stop installed a drift snooze")
        system.onSchedule = { _ in snoozed.fulfill() }
        watch.stopDriftAlarm()
        await waitFor(snoozed)
        let snooze = try XCTUnwrap(system.pending.keys.first)
        let snoozeDeadline = try XCTUnwrap(system.pending[snooze])
        system.cancelLate = [snooze]

        system.advance(by: 20)
        let again = expectation(description: "drift alarm sounded again")
        system.onSchedule = { _ in again.fulfill() }
        watch.ingest(point: try XCTUnwrap(AnchorAlarm.Point(latitude: 0, longitude: 0)), accuracy: 5, measuredAt: .now)
        XCTAssertEqual(watch.watch?.isDrifting, false)
        await waitFor(again)
        XCTAssertTrue(system.cancelAttempts.contains(snooze))
        XCTAssertFalse(system.pending.values.contains(snoozeDeadline))
        let last = try XCTUnwrap(system.attempts.last)
        XCTAssertEqual(last.deadline.timeIntervalSince(system.wallTime), 2, accuracy: 0.5)
    }

    // MARK: Every anchor alarm is a safety event

    // Review of #304 at 601c1db (AnchorGPSWatchdog.swift:158): an alarm stopped before this
    // app saw it sounding (from the Lock Screen, say) fired no `SafetyEvents`, so a recording
    // kept announcing records after it. Each way an anchor alarm comes due, is scheduled to
    // ring, rings or is stopped now fires one; each test below fails without its own.

    /// Waits up to 5 s for `SafetyEvents.count` to move on from `before`.
    private func waitForSafetyEvent(after before: Int, _ message: String) async {
        for _ in 0..<500 where SafetyEvents.count == before {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(SafetyEvents.count, before, message)
    }

    private func installedWatchdog(_ system: FakeAlarms) async throws -> (AnchorGPSWatchdog, UUID) {
        let watchdog = system.makeWatchdog()
        let installed = expectation(description: "GPS backup scheduled")
        system.onSchedule = { _ in installed.fulfill() }
        watchdog.start()
        await waitFor(installed)
        system.onSchedule = nil
        return (watchdog, try XCTUnwrap(system.pending.keys.first))
    }

    func testAGPSLossAlarmStoppedFromTheLockScreenUnseenIsASafetyEvent() async throws {
        let system = FakeAlarms()
        let (watchdog, id) = try await installedWatchdog(system)
        // It rings and the user stops it from the Lock Screen before any snapshot shows it.
        system.advance(by: 120)
        system.fire(id)
        system.sounding.remove(id)
        let before = SafetyEvents.count
        await watchdog.reconcileAfterSystemStop(id: id)
        XCTAssertNotEqual(SafetyEvents.count, before)
        XCTAssertFalse(watchdog.hasSoundingAlarm, "never seen sounding")
        watchdog.stop()
    }

    func testAGPSLossAlarmStoppedInTheAppUnseenIsASafetyEvent() async throws {
        let system = FakeAlarms()
        let (watchdog, id) = try await installedWatchdog(system)
        // A forward wall-clock correction rings it early; the app stops it before reading it.
        system.wallTime.addTimeInterval(300)
        system.fire(id)
        let before = SafetyEvents.count
        watchdog.stopSoundingAlarms()
        XCTAssertEqual(system.stoppedByApp, [id])
        XCTAssertNotEqual(SafetyEvents.count, before)
        watchdog.stop()
    }

    func testAGPSLossAlarmComingDueIsASafetyEvent() async throws {
        let system = FakeAlarms()
        let (watchdog, _) = try await installedWatchdog(system)
        system.advance(by: 121)
        let before = SafetyEvents.count
        watchdog.reconcile()
        await waitForSafetyEvent(after: before, "due, before any snapshot shows it ringing")
        watchdog.stop()
    }

    func testALateGPSLossCancelIsASafetyEvent() async throws {
        let system = FakeAlarms()
        let (watchdog, id) = try await installedWatchdog(system)
        system.cancelLate = [id]
        system.advance(by: 20)
        let before = SafetyEvents.count
        watchdog.renew(fixAge: 0, assessment: .withinOrUncertain)
        await waitForSafetyEvent(after: before, "a cancel that may have silenced it as it rang")
        XCTAssertTrue(system.cancelAttempts.contains(id))
        watchdog.stop()
    }

    /// A drift watch restored with these saved fields (none: not armed), and its alarms.
    private func driftWatch(_ fields: String?, sounding: Set<UUID> = []) throws -> (AnchorWatch, FakeAlarms) {
        let suite = "AnchorDriftAlarmTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        if let fields {
            defaults.set(
                Data(#"{"point":{"latitude":0,"longitude":0},"radius":10,\#(fields)}"#.utf8),
                forKey: "anchorWatch.configuration")
        }
        let system = FakeAlarms()
        system.sounding = sounding
        let watch = AnchorWatch(
            system: system.driver, clock: { .init(uptime: system.uptime, wallTime: system.wallTime) },
            defaults: defaults, gpsWatchdog: FakeAlarms().makeWatchdog())
        return (watch, system)
    }

    func testADriftAlarmStoppedFromTheLockScreenUnseenIsASafetyEvent() async throws {
        // Due before this launch; it rang and was stopped from the Lock Screen unseen.
        let (watch, _) = try driftWatch(#""confirmedOutside":true,"alertPending":true"#)
        let before = SafetyEvents.count
        await watch.reconcileAfterSystemStop(id: AnchorWatch.soundID)
        XCTAssertNotEqual(SafetyEvents.count, before)
        XCTAssertFalse(watch.ownsAudio, "stopped: nothing left for the latch to see later")
    }

    func testADriftAlarmStoppedInTheAppUnseenIsASafetyEvent() throws {
        let (watch, system) = try driftWatch(
            #""confirmedOutside":true,"alertPending":true"#, sounding: [AnchorWatch.soundID])
        let before = SafetyEvents.count
        watch.stopDriftAlarm()
        XCTAssertEqual(system.stoppedByApp, [AnchorWatch.soundID])
        XCTAssertNotEqual(SafetyEvents.count, before)
    }

    func testADriftAlarmScheduledToRingIsASafetyEvent() throws {
        // Snoozed before this launch, nothing pending: the re-alert is scheduled.
        let (watch, _) = try driftWatch(
            #""confirmedOutside":true,"alertPending":false,"snooze":{"measuredAt":1000,"deadline":1060}"#)
        let before = SafetyEvents.count
        watch.reconcileSound()
        XCTAssertNotEqual(SafetyEvents.count, before)
    }

    func testADriftAlarmThatCannotBeScheduledIsASafetyEvent() throws {
        let (watch, system) = try driftWatch(#""confirmedOutside":true,"alertPending":true"#)
        system.snapshotFailures = 1
        let before = SafetyEvents.count
        watch.reconcileSound()
        XCTAssertTrue(watch.alarmError)
        XCTAssertNotEqual(SafetyEvents.count, before)
    }

    private func captureInterruptedInstall(
        in original: FakeAlarms, defaults: UserDefaults, install: () -> Void
    ) async throws -> FakeAlarms {
        let attempted = expectation(description: "schedule has reached AlarmKit")
        let restored = FakeAlarms()
        var checkpoint: Data?
        original.onSchedule = { _ in
            // Capture the system state and the checkpoint before the app can
            // handle the schedule result or clean up any older alarms.
            checkpoint = defaults.data(forKey: Self.watchdogStorageKey)
            restored.pending = original.pending
            restored.sounding = original.sounding
            restored.wallTime = original.wallTime
            restored.uptime = original.uptime
            attempted.fulfill()
        }
        defer { original.onSchedule = nil }
        install()
        await waitFor(attempted)
        defaults.set(try XCTUnwrap(checkpoint), forKey: Self.watchdogStorageKey)
        return restored
    }

    private func waitFor(_ event: XCTestExpectation) async {
        let result = await XCTWaiter.fulfillment(of: [event], timeout: 5)
        XCTAssertEqual(result, .completed)
    }

    @MainActor
    private final class FakeAlarms {
        private enum Failure: Error { case schedule, remove }

        var wallTime = Date(timeIntervalSince1970: 10_000)
        var uptime = 1_000.0
        var failScheduleAttempts: Set<Int> = []
        var removeFailures = 0
        var failedRemovals = 0
        var pending: [UUID: Date] = [:]
        var sounding: Set<UUID> = []
        var attempts: [(id: UUID, deadline: Date)] = []
        var pendingAtSchedule: [Int] = []
        var holdFirstSchedule = false
        var holdSchedule: Int?
        var snapshotFailures = 0
        var stoppedByApp: Set<UUID> = []
        var cancelAttempts: Set<UUID> = []
        /// Cancels of these alarms report that iOS ran them too late (`cancelledLate`).
        var cancelLate: Set<UUID> = []
        var onSnapshot: (() -> Void)?
        var onSchedule: ((Int) -> Void)?
        var onRemove: ((UUID) -> Void)?
        var onFailedRemove: ((UUID) -> Void)?
        private var firstSchedule: CheckedContinuation<Void, Never>?
        private let changes = AsyncStream<AnchorSystemAlarms.Snapshot>.makeStream()

        func makeWatchdog(
            defaults: UserDefaults? = nil, retryDelay: Duration = .milliseconds(20),
            checkInterval: Duration = .seconds(15)
        ) -> AnchorGPSWatchdog {
            AnchorGPSWatchdog(
                system: driver, clock: { .init(uptime: self.uptime, wallTime: self.wallTime) },
                defaults: defaults, retryDelay: retryDelay, checkInterval: checkInterval)
        }

        func advance(by interval: TimeInterval) {
            wallTime.addTimeInterval(interval)
            uptime += interval
        }

        var driver: AnchorSystemAlarms {
            .init(
                snapshot: {
                    if self.snapshotFailures > 0 {
                        self.snapshotFailures -= 1
                        throw Failure.schedule
                    }
                    self.onSnapshot?()
                    return .init(pending: self.pending, sounding: self.sounding)
                },
                schedule: { id, deadline in
                    let attempt = self.attempts.count + 1
                    self.attempts.append((id, deadline))
                    self.pendingAtSchedule.append(self.pending.count)
                    if self.failScheduleAttempts.contains(attempt) {
                        self.onSchedule?(attempt)
                        throw Failure.schedule
                    }
                    if attempt == 1, self.holdFirstSchedule {
                        await withCheckedContinuation { continuation in
                            self.firstSchedule = continuation
                            self.onSchedule?(attempt)
                        }
                        self.pending[id] = deadline
                    } else {
                        self.pending[id] = deadline
                        if attempt == self.holdSchedule {
                            await withCheckedContinuation { continuation in
                                self.firstSchedule = continuation
                                self.onSchedule?(attempt)
                            }
                        } else {
                            self.onSchedule?(attempt)
                        }
                    }
                },
                cancelPending: { id in
                    self.cancelAttempts.insert(id)
                    guard self.pending[id] != nil else { return .notCancelled }
                    if self.removeFailures > 0 {
                        self.removeFailures -= 1
                        self.failedRemovals += 1
                        self.onFailedRemove?(id)
                        throw Failure.remove
                    }
                    self.pending.removeValue(forKey: id)
                    self.onRemove?(id)
                    return self.cancelLate.contains(id) ? .cancelledLate : .cancelled
                },
                stopSounding: { id in
                    guard self.sounding.remove(id) != nil else { return false }
                    self.stoppedByApp.insert(id)
                    return true
                },
                observeChanges: { changed in
                    for await snapshot in self.changes.stream { changed(snapshot) }
                }
            )
        }

        func emitChange() {
            changes.continuation.yield(.init(pending: pending, sounding: sounding))
        }

        func fire(_ id: UUID) {
            pending.removeValue(forKey: id)
            sounding.insert(id)
        }

        func resumeSchedule() { resumeFirstSchedule() }

        func resumeFirstSchedule() {
            firstSchedule?.resume()
            firstSchedule = nil
        }
    }
}

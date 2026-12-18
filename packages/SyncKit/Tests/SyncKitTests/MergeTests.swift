import Foundation
import Testing

@testable import SyncKit

/// Stamps, the clock, record IDs and last-writer-wins merging (docs/PLAN.md §7, Records).
@Suite struct MergeTests {
    let session = UUID(uuidString: "6F1C1D52-3C2B-4D7E-9A51-0B8E3F6C2A10")!

    @Test func stampsOrderByRevisionThenDevice() {
        #expect(SyncStamp(revision: 1, device: "b") < SyncStamp(revision: 2, device: "a"))
        #expect(SyncStamp(revision: 2, device: "a") < SyncStamp(revision: 2, device: "b"))
        #expect(!(SyncStamp(revision: 2, device: "a") < SyncStamp(revision: 2, device: "a")))
    }

    /// #386: a collected version orders right after the one it removes, whichever device
    /// made that one, and before any later revision; every device derives the same stamp.
    @Test func collectedStampsFollowTheVersionTheyRemove() throws {
        let live = SyncStamp(revision: 1_000, device: UUID().uuidString.lowercased())
        let collected = SyncStamp.collecting(live)
        #expect(collected.isCollected && !live.isCollected)
        #expect(live < collected)
        #expect(SyncStamp(revision: 1_000, device: "ffffffff-ffff-ffff-ffff-ffffffffffff") < collected)
        #expect(collected < SyncStamp(revision: 1_001, device: "0"))
        #expect(SyncStamp.collecting(SyncStamp(revision: 1_000, device: "other")) == collected)
        // It travels in an envelope like any stamp, and a local change orders after it.
        #expect(collected.isEncodable)
        var ledger = SyncLedger(device: "a")
        let id = SyncRecordID(.waypoint, session)
        ledger.commit(collected, isTombstone: true, for: id, now: 0)
        #expect(ledger.recordLocalChange(to: id, now: 0) > collected)
    }

    @Test func theClockNeverGoesBackwards() {
        var clock = SyncClock()
        let first = clock.next(now: 100, device: "a")
        #expect(first.revision == 100_000)
        // The wall clock is corrected backwards: revisions keep increasing.
        let second = clock.next(now: 50, device: "a")
        #expect(second.revision == 100_001)
        // Seeing another device's later stamp moves the clock past it.
        clock.observe(SyncStamp(revision: 500_000, device: "b"), now: 101)
        #expect(clock.next(now: 101, device: "a").revision == 500_001)
        // Nonsense times don't break it.
        #expect(clock.next(now: .nan, device: "a").revision == 500_002)
        #expect(clock.next(now: -5, device: "a").revision == 500_003)
        #expect(clock.next(now: .infinity, device: "a").revision == 500_004)
    }

    @Test func recordIDsHaveOneSpelling() {
        let id = SyncRecordID(.sessionRecording, session)
        #expect(id.rawValue == "session.recording/6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10")
        #expect(SyncRecordID(rawValue: id.rawValue) == id)
        #expect(SyncRecordID(rawValue: "settings") == .settings)
        for bad in [
            "session.recording/6F1C1D52-3C2B-4D7E-9A51-0B8E3F6C2A10", "session.recording", "settings/x",
            "session.recording/not-a-uuid", "unknown/6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10",
            "session.recording/6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10/extra", "",
        ] {
            #expect(SyncRecordID(rawValue: bad) == nil, "\(bad)")
        }
        for kind in SyncRecordID.Kind.allCases where !kind.isSingleton {
            let id = SyncRecordID(kind, session)
            #expect(SyncRecordID(rawValue: id.rawValue) == id)
        }
    }

    @Test func routeAndWaypointIDsHaveOneSpelling() {
        let route = SyncRecordID(.route, session)
        let waypoint = SyncRecordID(.waypoint, session)
        #expect(route.rawValue == "route/6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10")
        #expect(waypoint.rawValue == "waypoint/6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10")
        #expect(SyncRecordID(rawValue: route.rawValue) == route)
        #expect(SyncRecordID(rawValue: waypoint.rawValue) == waypoint)
        #expect(SyncRecordID(rawValue: "route") == nil)
        #expect(SyncRecordID(rawValue: "waypoint") == nil)
        #expect(!SyncRecordID.Kind.route.isImmutable && !SyncRecordID.Kind.waypoint.isImmutable)
    }

    @Test func oneEditStampsAllItsRecordsAlikeAfterEachOfThem() throws {
        let route = SyncRecordID(.route, session)
        let kept = SyncRecordID(.waypoint, UUID())
        let removed = SyncRecordID(.waypoint, UUID())
        var phone = SyncLedger(device: "phone")
        var pad = SyncLedger(device: "pad")
        #expect(phone.recordLocalChanges([:], now: 10) == nil)
        // The waypoint was edited on the pad later than anything the phone stamped.
        let padEdit = pad.recordLocalChange(to: kept, now: 50)
        #expect(phone.decide(incoming: padEdit, for: kept, now: T) == .apply)
        phone.commit(padEdit, isTombstone: false, for: kept, now: T)
        phone.recordLocalChange(to: route, now: 10)

        let edit = phone.recordLocalChanges([route: false, kept: false, removed: true], now: 20)
        let stamp = try #require(edit)
        #expect(stamp > padEdit)
        #expect(phone.entry(for: route) == .init(stamp: stamp, isTombstone: false))
        #expect(phone.entry(for: kept) == .init(stamp: stamp, isTombstone: false))
        #expect(phone.entry(for: removed) == .init(stamp: stamp, isTombstone: true))
        // A newer version waiting to be written orders the edit after it too, and the edit
        // takes its place.
        let waiting = SyncStamp(revision: stamp.revision + 1_000, device: "pad")
        #expect(phone.decide(incoming: waiting, for: removed, now: T) == .apply)
        let second = phone.recordLocalChanges([route: false, removed: false], now: 20)
        let next = try #require(second)
        #expect(next > waiting)
        #expect(phone.pending[removed] == nil)
        // Later single changes still order after the shared stamp.
        #expect(phone.recordLocalChange(to: kept, now: 0) > next)
    }

    @Test func newerWinsOlderIsKeptEqualIsCurrent() {
        #expect(SyncLedger.decision(local: nil, incoming: .init(revision: 1, device: "a")) == .apply)
        let local = SyncStamp(revision: 10, device: "a")
        #expect(SyncLedger.decision(local: local, incoming: .init(revision: 11, device: "a")) == .apply)
        #expect(SyncLedger.decision(local: local, incoming: .init(revision: 10, device: "b")) == .apply)
        #expect(SyncLedger.decision(local: local, incoming: local) == .alreadyCurrent)
        #expect(SyncLedger.decision(local: local, incoming: .init(revision: 9, device: "z")) == .keepLocal)
    }

    @Test func deletionAndUndoSync() {
        let id = SyncRecordID(.sessionTrim, session)
        var phone = SyncLedger(device: "phone")
        var pad = SyncLedger(device: "pad")
        let edit = phone.recordLocalChange(to: id, now: 10)
        #expect(pad.decide(incoming: edit, for: id, now: T) == .apply)
        pad.commit(edit, isTombstone: false, for: id, now: T)

        // Deleted on the pad: the tombstone wins over the older edit on the phone.
        let deletion = pad.recordLocalChange(to: id, isTombstone: true, now: 20)
        #expect(phone.decide(incoming: deletion, for: id, now: T) == .apply)
        phone.commit(deletion, isTombstone: true, for: id, now: T)
        #expect(phone.entry(for: id)?.isTombstone == true)

        // Restored from Recently Deleted on the phone: a newer write wins over the tombstone.
        let restore = phone.recordLocalChange(to: id, now: 25)
        #expect(pad.decide(incoming: restore, for: id, now: T) == .apply)
        pad.commit(restore, isTombstone: false, for: id, now: T)
        #expect(pad.entry(for: id) == phone.entry(for: id))
        #expect(pad.entry(for: id)?.isTombstone == false)
    }

    @Test func aChangeMadeAfterSeeingAnotherAlwaysWinsEvenWithASlowClock() {
        let id = SyncRecordID(.sessionDetails, session)
        var fast = SyncLedger(device: "fast")
        var slow = SyncLedger(device: "slow")
        let fastEdit = fast.recordLocalChange(to: id, now: 1_000)
        _ = slow.decide(incoming: fastEdit, for: id, now: T)
        slow.commit(fastEdit, isTombstone: false, for: id, now: T)
        // The slow device's clock is an hour behind, but its edit came after.
        let slowEdit = slow.recordLocalChange(to: id, now: 1_000 - 3600)
        #expect(slowEdit > fastEdit)
        #expect(fast.decide(incoming: slowEdit, for: id, now: T) == .apply)
    }

    @Test func devicesConvergeWhateverTheDeliveryOrder() {
        // Three devices edit and delete three records; every device receives every version,
        // in a different order. All end with the same winners.
        let ids = (0..<3).map { _ in SyncRecordID(.sessionDetails, UUID()) }
        var versions: [(SyncRecordID, SyncStamp, Bool)] = []
        for (n, device) in ["a", "b", "c"].enumerated() {
            var ledger = SyncLedger(device: device)
            for (i, id) in ids.enumerated() {
                let stamp = ledger.recordLocalChange(
                    to: id, isTombstone: (n + i) % 3 == 0, now: Double(10 + (n * 7 + i * 5) % 4))
                versions.append((id, stamp, (n + i) % 3 == 0))
            }
        }
        var generator = SeededGenerator(seed: 42)
        var results: [[SyncRecordID: SyncLedger.Entry]] = []
        for device in ["x", "y", "z", "w"] {
            var ledger = SyncLedger(device: device)
            for (id, stamp, tombstone) in versions.shuffled(using: &generator) {
                if ledger.decide(incoming: stamp, for: id, now: T) == .apply {
                    ledger.commit(stamp, isTombstone: tombstone, for: id, now: T)
                }
            }
            results.append(ledger.entries)
        }
        #expect(Set(results.map { $0.mapValues(\.stamp) }).count == 1)
        for id in ids {
            let newest = versions.filter { $0.0 == id }.max { $0.1 < $1.1 }!
            #expect(results[0][id]?.stamp == newest.1)
            #expect(results[0][id]?.isTombstone == newest.2)
        }
    }

    @Test func commitIgnoresOlderAndRepeatedVersions() {
        let id = SyncRecordID(.voyage, session)
        var ledger = SyncLedger(device: "a")
        ledger.commit(.init(revision: 5, device: "b"), isTombstone: false, for: id, now: T)
        ledger.commit(.init(revision: 3, device: "b"), isTombstone: true, for: id, now: T)
        ledger.commit(.init(revision: 5, device: "b"), isTombstone: true, for: id, now: T)
        #expect(ledger.entry(for: id) == .init(stamp: .init(revision: 5, device: "b"), isTombstone: false))
        #expect(ledger.clock.highestSeen == 5)
    }

    /// Review of #338: purging old tombstones let a transport bring a deleted record back
    /// by replaying an older envelope. Tombstones now stay for good.
    @Test func tombstonesOutliveRecentlyDeleted() {
        let id = SyncRecordID(.sessionTrim, session)
        var ledger = SyncLedger(device: "a")
        let edit = ledger.recordLocalChange(to: id, now: 100)
        ledger.recordLocalChange(to: id, isTombstone: true, now: 200)
        // Long after the 30 days, the transport replays the edit.
        #expect(ledger.decide(incoming: edit, for: id, now: T) == .keepLocal)
        #expect(ledger.entry(for: id)?.isTombstone == true)
    }

    /// Review of #338: an authentic stamp at Int64.max made the next local change overflow.
    /// Clamping at the limit gave two edits the same stamp; refusing to seal past it stopped
    /// every later edit. Now a far-future stamp moves the clock at most a day, and only the
    /// record carrying it orders its edits after it.
    @Test func farFutureStampsStayOnTheirRecord() throws {
        let now = 1_765_000_000.0
        var ledger = SyncLedger(device: "a")
        let poisoned = SyncRecordID(.sessionDetails, UUID())
        let unrelated = SyncRecordID(.sessionTrim, session)
        #expect(ledger.decide(incoming: SyncStamp(revision: .max, device: "b"), for: poisoned, now: now) == .refused)
        #expect(ledger.clock.highestSeen == 0)
        let absurd = SyncStamp(revision: SyncStamp.maximumRevision, device: "b")
        _ = ledger.decide(incoming: absurd, for: poisoned, now: now)
        ledger.commit(absurd, isTombstone: false, for: poisoned, now: now)
        #expect(ledger.clock.highestSeen == Int64(now * 1000) + SyncClock.maximumDrift)

        // Unrelated edits keep sealable, increasing stamps.
        let first = ledger.recordLocalChange(to: unrelated, now: now)
        let second = ledger.recordLocalChange(to: unrelated, now: now)
        #expect(first < second)
        #expect(second.revision <= Int64(now * 1000) + SyncClock.maximumDrift + 2)
        _ = try Envelope.seal(SyncRecord(id: unrelated, stamp: second, body: .tombstone), with: Fixture.key)

        // An edit of the poisoned record still orders after what this device saw for it, so
        // it never silently loses; past the limit it can't be sealed, and only it.
        let edit = ledger.recordLocalChange(to: poisoned, now: now)
        #expect(edit > absurd)
        #expect(throws: EnvelopeError.invalidRecord) {
            try Envelope.seal(SyncRecord(id: poisoned, stamp: edit, body: .tombstone), with: Fixture.key)
        }
        let again = ledger.recordLocalChange(to: poisoned, now: now)
        #expect(again > edit)

    }

    /// Re-check of #338: a saved clock at the limit decoded to the limit, so a new record's
    /// first change got limit + 1 and couldn't be sealed.
    @Test func aStoredClockAtTheLimitStillSealsNewRecords() throws {
        let stored = Data(#"{"highestSeen":9223372036854775807}"#.utf8)
        var clock = try JSONDecoder().decode(SyncClock.self, from: stored)
        for now in [1_765_000_000.0, .infinity, 1e300] {
            let stamp = clock.next(now: now, device: "a")
            #expect(stamp.revision <= SyncStamp.maximumRevision)
            _ = try Envelope.seal(SyncRecord(id: .settings, stamp: stamp, body: .tombstone), with: Fixture.key)
        }
        var observed = SyncClock(highestSeen: .max)
        observed.observe(SyncStamp(revision: SyncStamp.maximumRevision, device: "b"), now: .infinity)
        #expect(observed.next(now: .infinity, device: "a").revision <= SyncStamp.maximumRevision)
    }

    /// Re-check of #338: a version two days ahead was decided but its write failed, so it
    /// was never committed. A local change made after that only moved past the one-day
    /// clock bound, and retrying the incoming version overwrote it.
    @Test func aLocalChangeAfterAFailedApplyWinsTheRetry() {
        let now = 1_765_000_000.0
        let id = SyncRecordID(.sessionDetails, session)
        var ledger = SyncLedger(device: "a")
        let ahead = SyncStamp(revision: Int64(now * 1000) + 2 * SyncClock.maximumDrift, device: "b")
        #expect(ledger.decide(incoming: ahead, for: id, now: now) == .apply)
        // The write fails: no commit. The person edits the record.
        let edit = ledger.recordLocalChange(to: id, now: now)
        #expect(edit > ahead)
        #expect(ledger.decide(incoming: ahead, for: id, now: now) == .keepLocal)
        #expect(ledger.pending[id] == nil)
        // Survives storage.
        _ = ledger.decide(incoming: SyncStamp(revision: edit.revision + 5, device: "b"), for: id, now: now)
        let restored = try? JSONDecoder().decode(SyncLedger.self, from: JSONEncoder().encode(ledger))
        #expect(restored == ledger)
        #expect(restored?.pending[id] != nil)
    }

    /// Re-check of #338: committing an Int64.max stamp, then editing the record, trapped on
    /// `revision + 1`. Out-of-range stamps are refused by the ledger and its decoder.
    @Test func aForgottenRecordTakesTheSameVersionAgainButTombstonesStay() {
        var ledger = SyncLedger(device: "a")
        let details = SyncRecordID(.sessionDetails, session)
        let recording = SyncRecordID(.sessionRecording, session)
        let stamp = SyncStamp(revision: 1_000, device: "b")
        #expect(ledger.decide(incoming: stamp, for: details, now: 1) == .apply)
        ledger.commit(stamp, isTombstone: false, for: details, now: 1)
        #expect(ledger.decide(incoming: stamp, for: details, now: 1) == .alreadyCurrent)

        ledger.forget(details)
        #expect(ledger.entry(for: details) == nil)
        #expect(ledger.decide(incoming: stamp, for: details, now: 1) == .apply, "the same version applies again")
        // A local change still orders after what the clock saw.
        #expect(ledger.recordLocalChange(to: details, now: 0) > stamp)

        let tombstone = SyncStamp(revision: 2_000, device: "b")
        _ = ledger.decide(incoming: tombstone, for: recording, now: 2)
        ledger.commit(tombstone, isTombstone: true, for: recording, now: 2)
        ledger.forget(recording)
        #expect(ledger.entry(for: recording)?.isTombstone == true, "tombstones are never forgotten")
        #expect(ledger.decide(incoming: SyncStamp(revision: 1_500, device: "b"), for: recording, now: 2) == .keepLocal)
    }

    @Test func discardingUncommittedStampsFreesTheLocalVersion() {
        var ledger = SyncLedger(device: "a")
        let id = SyncRecordID(.sessionDetails, session)
        let local = ledger.recordLocalChange(to: id, now: 1)
        let newer = SyncStamp(revision: local.revision + 10, device: "b")
        #expect(ledger.decide(incoming: newer, for: id, now: 1) == .apply)
        #expect(ledger.pending[id] == newer, "accepted, not committed (its write failed)")

        ledger.discardUncommitted()
        #expect(ledger.pending.isEmpty)
        #expect(ledger.entry(for: id)?.stamp == local)
    }

    @Test func outOfRangeStampsAreRefusedNotStored() {
        let id = SyncRecordID(.sessionTrim, session)
        var ledger = SyncLedger(device: "a")
        for revision in [Int64.max, SyncStamp.maximumRevision + 1, -1] {
            let stamp = SyncStamp(revision: revision, device: "b")
            #expect(ledger.decide(incoming: stamp, for: id, now: T) == .refused)
            ledger.commit(stamp, isTombstone: false, for: id, now: T)
        }
        #expect(ledger.decide(incoming: SyncStamp(revision: 1, device: ""), for: id, now: T) == .refused)
        #expect(ledger.entry(for: id) == nil)
        #expect(ledger.recordLocalChange(to: id, now: T).revision == Int64(T * 1000))
        let stored = Data(
            #"{"device":"a","clock":{"highestSeen":1},"entries":{"settings":{"stamp":{"revision":9223372036854775807,"device":"b"},"isTombstone":false}}}"#
                .utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SyncLedger.self, from: stored) }
        // Re-check of #338: a stored pending stamp past the limit, which `decide` never makes.
        let pendingPastLimit = Data(
            #"{"device":"a","clock":{"highestSeen":1},"entries":{},"pending":{"settings":{"revision":253402300800000,"device":"b"}}}"#
                .utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SyncLedger.self, from: pendingPastLimit) }
    }

    @Test func aStampWithinTheDriftBoundMovesTheClock() {
        var clock = SyncClock()
        let now = 1_000.0
        clock.observe(SyncStamp(revision: 1_000_000 + 3_600_000, device: "b"), now: now)
        #expect(clock.next(now: now, device: "a").revision == 4_600_001)
        clock.observe(SyncStamp(revision: 1_000_000 + 10 * SyncClock.maximumDrift, device: "b"), now: now)
        #expect(clock.highestSeen == 1_000_000 + SyncClock.maximumDrift)
    }

    @Test func theLedgerSurvivesStorage() throws {
        var ledger = SyncLedger(device: "a")
        ledger.recordLocalChange(to: SyncRecordID(.sessionRecording, session), now: 1)
        ledger.recordLocalChange(to: .settings, isTombstone: true, now: 2)
        let data = try JSONEncoder().encode(ledger)
        #expect(String(decoding: data, as: UTF8.self).contains("6f1c1d52-3c2b-4d7e-9a51-0b8e3f6c2a10"))
        #expect(try JSONDecoder().decode(SyncLedger.self, from: data) == ledger)
        let bad = Data(
            #"{"device":"a","clock":{"highestSeen":1},"entries":{"nope":{"stamp":{"revision":1,"device":"a"},"isTombstone":false}}}"#
                .utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SyncLedger.self, from: bad) }
    }
}

/// "Now" for merges in tests (unix time, s): in 2033, after every test stamp, so the drift
/// bound only matters in the tests about it.
let T: Double = 2_000_000_000

/// A deterministic generator, so shuffles reproduce.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

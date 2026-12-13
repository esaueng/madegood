import Foundation
import SyncKit

/// What the coordinator (`SessionSync`) needs from a place that stores sealed records: the
/// CloudKit private database in the app (`CloudKitTransport`), an in-memory zone in tests.
/// It is shaped like CKSyncEngine: the coordinator marks records as changed by their opaque
/// names, and the transport asks for each sealed record when it sends, and reports what it
/// fetched, saved or failed to save. Only sealed records and the key check ever reach it.
protocol SyncTransport: AnyObject, Sendable {
    /// Whether an iCloud account is signed in and available.
    func accountIsAvailable() async throws -> Bool
    /// The zone's key-check record.
    func keyCheck() async throws -> KeyCheckLookup
    /// Creates the zone (no change if it exists).
    func createZone() async throws
    /// Saves the key check only if the zone has none (a conditional save). Nil when this
    /// check was saved; otherwise the check already there, which won.
    func createKeyCheck(_ check: Data) async throws -> Data?
    /// Starts syncing with `delegate`, from the state it last reported (nil: from scratch).
    func start(delegate: any SyncTransportDelegate, state: Data?) async
    /// Marks records to be sent, by opaque name.
    func enqueue(_ names: [String]) async
    /// Fetches what changed in the zone now (also runs on its own, after a push).
    func fetchChanges() async throws
    /// Sends what is queued now (also runs on its own).
    func sendChanges() async throws
    /// Fetches these records from the zone now, by opaque name, whatever changed since the
    /// last fetch; a name the zone doesn't hold is left out. Throws `.zoneMissing` when there
    /// is no zone.
    func fetchRecords(named names: [String]) async throws -> [TransportRecord]
    /// Stops syncing. Queued names are forgotten; the coordinator queues them again.
    func stop() async
    /// Deletes the zone and everything in it.
    func deleteZone() async throws
}

enum KeyCheckLookup: Equatable, Sendable {
    /// There is no sync zone.
    case zoneMissing
    /// The zone has no key check.
    case absent
    case found(Data)
}

enum SyncTransportError: Error, Equatable, Sendable {
    case noAccount
    /// Couldn't reach the service (offline, throttled, busy): try again later.
    case network
    case quotaExceeded
    case zoneMissing
    case other
}

/// A sealed record as a transport delivers it.
struct TransportRecord: Equatable, Sendable {
    var name: String
    var envelope: Data
}

enum SyncActivity: Sendable {
    case fetching
    case fetched
    case sending
    case sent
}

protocol SyncTransportDelegate: AnyObject, Sendable {
    /// The record queued under `name`, sealed with its newest version; nil to drop it.
    func sealedRecord(named name: String) async -> SealedRecord?
    /// Records fetched from the zone, or the zone's newer copy of one this device tried to
    /// save (a conflict): open and merge them.
    func received(_ records: [TransportRecord]) async
    /// The key check changed in the zone (nil: it was deleted).
    func keyCheckChanged(_ check: Data?) async
    func sent(_ names: [String]) async
    func failedToSend(_ names: [String], _ error: SyncTransportError) async
    /// The zone was deleted (on another device, or the account's data was reset).
    func zoneWasRemoved() async
    /// The iCloud account signed in (true) or signed out or changed (false).
    func accountChanged(signedIn: Bool) async
    func transportStateChanged(_ state: Data?) async
    func activity(_ activity: SyncActivity) async
}

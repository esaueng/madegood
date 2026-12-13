import CloudKit
import Foundation
import SyncKit

/// How sealed records and the key check are stored as CloudKit records (docs/formats.md,
/// "CloudKit layout"). A sealed record is a `SealedRecord` record named by its opaque name,
/// with exactly one field: the envelope as bytes, or as an asset above 512 KiB. No dates,
/// sizes, kinds or IDs: CloudKit's own metadata (sizes, change times) is all Apple sees.
enum CloudKitRecordMapping {
    static let zoneName = "MadeGoodSync"
    static let sealedRecordType = "SealedRecord"
    static let keyCheckRecordType = "KeyCheck"
    /// The envelope's bytes, when it is at most `inlineLimit`.
    static let envelopeField = "envelope"
    /// The envelope as a file, when it is larger.
    static let envelopeAssetField = "envelopeAsset"
    static let keyCheckField = "check"
    /// The largest envelope stored inline (a record's fields are limited to 1 MB in all).
    static let inlineLimit = 512 * 1024

    static func zoneID() -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    }

    static func keyCheckID(in zone: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: KeyCheck.recordName, zoneID: zone)
    }

    /// The CloudKit record for a sealed record. `systemFields` (from `systemFields(of:)`)
    /// carries the server's change tag, so a save replaces the version this device last
    /// saw; without it the save only creates. A large envelope is written to a file in
    /// `assetDirectory` for upload.
    static func record(
        for sealed: SealedRecord, zoneID: CKRecordZone.ID, systemFields: Data?, assetDirectory: URL
    ) throws -> CKRecord {
        let record =
            systemFields.flatMap(record(fromSystemFields:))
            ?? CKRecord(recordType: sealedRecordType, recordID: CKRecord.ID(recordName: sealed.name, zoneID: zoneID))
        if sealed.envelope.count <= inlineLimit {
            record[envelopeField] = sealed.envelope as NSData
            record[envelopeAssetField] = nil
        } else {
            try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
            let file = assetDirectory.appendingPathComponent("\(sealed.name)-\(UUID().uuidString).envelope")
            try sealed.envelope.write(to: file, options: .atomic)
            record[envelopeAssetField] = CKAsset(fileURL: file)
            record[envelopeField] = nil
        }
        return record
    }

    /// The opaque name and envelope a fetched record holds; nil for anything else.
    static func transportRecord(from record: CKRecord) -> TransportRecord? {
        guard record.recordType == sealedRecordType, SyncKey.isOpaqueName(record.recordID.recordName) else {
            return nil
        }
        if let data = record[envelopeField] as? Data {
            return TransportRecord(name: record.recordID.recordName, envelope: data)
        }
        if let url = (record[envelopeAssetField] as? CKAsset)?.fileURL, let data = try? Data(contentsOf: url) {
            return TransportRecord(name: record.recordID.recordName, envelope: data)
        }
        return nil
    }

    static func keyCheckRecord(_ check: Data, zoneID: CKRecordZone.ID) -> CKRecord {
        let record = CKRecord(recordType: keyCheckRecordType, recordID: keyCheckID(in: zoneID))
        record[keyCheckField] = check as NSData
        return record
    }

    static func keyCheck(of record: CKRecord) -> Data? {
        record[keyCheckField] as? Data
    }

    static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}

/// iCloud sync through CloudKit: the private database of the person's iCloud account, one
/// custom zone, synced with CKSyncEngine (zone change tokens, and silent pushes from the
/// subscription it creates). The key check is read and created directly, with a conditional
/// save. Everything else it stores comes from `SessionSync` already sealed.
final class CloudKitTransport: NSObject, SyncTransport, CKSyncEngineDelegate, @unchecked Sendable {
    private let containerIdentifier: String?
    private let zoneID = CloudKitRecordMapping.zoneID()
    private let directory: URL
    private let lock = NSLock()
    private var engine: CKSyncEngine?
    private weak var delegate: (any SyncTransportDelegate)?
    /// The last server version of each record this device saw (its change tag), by name, so
    /// a save replaces it rather than conflicting. Kept beside the sync state.
    private var systemFields: [String: Data] = [:]
    private var systemFieldsLoaded = false

    /// `containerIdentifier`: the app's container (Info.plist `MadeGoodCloudKitContainer`).
    init(containerIdentifier: String?, directory: URL) {
        self.containerIdentifier = containerIdentifier
        self.directory = directory
    }

    static var app: CloudKitTransport {
        let identifier = Bundle.main.object(forInfoDictionaryKey: "MadeGoodCloudKitContainer") as? String
        return CloudKitTransport(
            containerIdentifier: identifier?.isEmpty == false ? identifier : nil, directory: SyncStateStore.appDirectory)
    }

    /// Created on first use, so a device that never turns sync on never touches CloudKit.
    private lazy var container: CKContainer = containerIdentifier.map(CKContainer.init(identifier:)) ?? .default()
    private var database: CKDatabase { lock.withLock { container }.privateCloudDatabase }
    private var assetDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SyncUploads", isDirectory: true)
    }
    private var systemFieldsURL: URL { directory.appendingPathComponent("cloudkit-records.plist") }

    // MARK: SyncTransport

    func accountIsAvailable() async throws -> Bool {
        do {
            return try await lock.withLock { container }.accountStatus() == .available
        } catch {
            throw Self.map(error)
        }
    }

    /// A pull reads the records but doesn't keep their system fields (change tags): a save
    /// sealed before it must still conflict with a newer version, never replace it.
    func fetchRecords(named names: [String]) async throws -> [TransportRecord] {
        guard !names.isEmpty else { return [] }
        let ids = names.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        var records: [TransportRecord] = []
        do {
            let results = try await database.records(for: ids)
            for id in ids {
                switch results[id] {
                case .success(let record):
                    if let sealed = CloudKitRecordMapping.transportRecord(from: record) { records.append(sealed) }
                case .failure(let error as CKError) where error.code == .unknownItem:
                    continue
                case .failure(let error):
                    throw error
                case nil:
                    continue
                }
            }
        } catch {
            throw Self.map(error)
        }
        return records
    }

    func keyCheck() async throws -> KeyCheckLookup {
        do {
            let record = try await database.record(for: CloudKitRecordMapping.keyCheckID(in: zoneID))
            return .found(CloudKitRecordMapping.keyCheck(of: record) ?? Data())
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            return .zoneMissing
        } catch let error as CKError where error.code == .unknownItem {
            return .absent
        } catch {
            throw Self.map(error)
        }
    }

    func createZone() async throws {
        do {
            let (saved, _) = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
            if case .failure(let error) = saved[zoneID] { throw error }
        } catch {
            throw Self.map(error)
        }
    }

    func createKeyCheck(_ check: Data) async throws -> Data? {
        let record = CloudKitRecordMapping.keyCheckRecord(check, zoneID: zoneID)
        do {
            // A new record saved only if the server has none: exactly one device's check wins.
            let (saved, _) = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            switch saved[record.recordID] {
            case .success, nil: return nil
            case .failure(let error): throw error
            }
        } catch let error as CKError where error.code == .serverRecordChanged {
            guard let server = error.serverRecord else { throw SyncTransportError.other }
            return CloudKitRecordMapping.keyCheck(of: server) ?? Data()
        } catch {
            throw Self.map(error)
        }
    }

    func start(delegate: any SyncTransportDelegate, state: Data?) async {
        let serialization = state.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let configuration = CKSyncEngine.Configuration(
            database: database, stateSerialization: serialization, delegate: self)
        lock.withLock {
            self.delegate = delegate
            loadSystemFieldsLocked()
            engine = CKSyncEngine(configuration)
        }
        try? FileManager.default.removeItem(at: assetDirectory)
    }

    func enqueue(_ names: [String]) async {
        let changes = names.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID)) }
        lock.withLock { engine }?.state.add(pendingRecordZoneChanges: changes)
    }

    func fetchChanges() async throws {
        guard let engine = lock.withLock({ engine }) else { return }
        do { try await engine.fetchChanges() } catch { throw Self.map(error) }
    }

    func sendChanges() async throws {
        guard let engine = lock.withLock({ engine }) else { return }
        do { try await engine.sendChanges() } catch { throw Self.map(error) }
    }

    func stop() async {
        lock.withLock {
            engine = nil
            delegate = nil
        }
    }

    func deleteZone() async throws {
        do {
            _ = try await database.deleteRecordZone(withID: zoneID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            // Already gone.
        } catch {
            throw Self.map(error)
        }
        lock.withLock {
            systemFields = [:]
            systemFieldsLoaded = true
            try? FileManager.default.removeItem(at: systemFieldsURL)
        }
    }

    // MARK: CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // Events from an engine this transport has let go of are ignored.
        guard let delegate = lock.withLock({ engine === syncEngine ? self.delegate : nil }) else { return }
        switch event {
        case .stateUpdate(let update):
            await delegate.transportStateChanged(try? JSONEncoder().encode(update.stateSerialization))
        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                await delegate.accountChanged(signedIn: true)
            case .signOut, .switchAccounts:
                forgetSystemFields()
                await delegate.accountChanged(signedIn: false)
            @unknown default:
                break
            }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) {
                forgetSystemFields()
                await delegate.zoneWasRemoved()
            }
        case .fetchedRecordZoneChanges(let changes):
            var records: [TransportRecord] = []
            for modification in changes.modifications where modification.record.recordID.zoneID == zoneID {
                let record = modification.record
                if record.recordID.recordName == KeyCheck.recordName {
                    await delegate.keyCheckChanged(CloudKitRecordMapping.keyCheck(of: record))
                    continue
                }
                remember(record)
                if let sealed = CloudKitRecordMapping.transportRecord(from: record) { records.append(sealed) }
            }
            for deletion in changes.deletions where deletion.recordID.zoneID == zoneID {
                if deletion.recordID.recordName == KeyCheck.recordName { await delegate.keyCheckChanged(nil) }
            }
            if !records.isEmpty { await delegate.received(records) }
        case .sentRecordZoneChanges(let sent):
            await handleSent(sent, delegate: delegate, engine: syncEngine)
        case .didFetchRecordZoneChanges(let fetched):
            if fetched.zoneID == zoneID, let error = fetched.error,
                error.code == .zoneNotFound || error.code == .userDeletedZone
            {
                await delegate.zoneWasRemoved()
            }
        case .willFetchChanges:
            await delegate.activity(.fetching)
        case .didFetchChanges:
            await delegate.activity(.fetched)
        case .willSendChanges:
            await delegate.activity(.sending)
        case .didSendChanges:
            await delegate.activity(.sent)
        case .sentDatabaseChanges, .willFetchRecordZoneChanges:
            break
        @unknown default:
            break
        }
    }

    private func handleSent(
        _ sent: CKSyncEngine.Event.SentRecordZoneChanges, delegate: any SyncTransportDelegate, engine: CKSyncEngine
    ) async {
        for record in sent.savedRecords {
            remember(record)
            removeAsset(of: record)
        }
        let saved = sent.savedRecords.map(\.recordID.recordName)
        if !saved.isEmpty { await delegate.sent(saved) }
        var conflicts: [TransportRecord] = []
        var failures: [SyncTransportError: [String]] = [:]
        for failure in sent.failedRecordSaves {
            removeAsset(of: failure.record)
            let name = failure.record.recordID.recordName
            switch failure.error.code {
            case .serverRecordChanged:
                // The zone has another version: merge it. If this device's is newer, the
                // coordinator queues it again, and it goes up with the server's change tag.
                if let server = failure.error.serverRecord {
                    remember(server)
                    if let record = CloudKitRecordMapping.transportRecord(from: server) { conflicts.append(record) }
                }
            case .unknownItem:
                // The server lost it: send it again as new.
                forgetSystemFields(of: name)
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(failure.record.recordID)])
            case .zoneNotFound, .userDeletedZone:
                failures[.zoneMissing, default: []].append(name)
            case .quotaExceeded:
                failures[.quotaExceeded, default: []].append(name)
            case .notAuthenticated:
                failures[.noAccount, default: []].append(name)
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited,
                .operationCancelled:
                failures[.network, default: []].append(name)
            default:
                failures[.other, default: []].append(name)
            }
        }
        if !conflicts.isEmpty { await delegate.received(conflicts) }
        for (error, names) in failures { await delegate.failedToSend(names, error) }
        saveSystemFields()
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let delegate = lock.withLock({ engine === syncEngine ? self.delegate : nil }) else { return nil }
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        let zoneID = self.zoneID
        let assets = assetDirectory
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] recordID in
            guard let self, recordID.zoneID == zoneID,
                let sealed = await delegate.sealedRecord(named: recordID.recordName),
                let record = try? CloudKitRecordMapping.record(
                    for: sealed, zoneID: zoneID, systemFields: self.systemFields(of: sealed.name), assetDirectory: assets)
            else {
                // Nothing to send under that name any more.
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
                return nil
            }
            return record
        }
    }

    // MARK: System fields

    private func remember(_ record: CKRecord) {
        guard record.recordType == CloudKitRecordMapping.sealedRecordType else { return }
        let data = CloudKitRecordMapping.systemFields(of: record)
        lock.withLock {
            loadSystemFieldsLocked()
            systemFields[record.recordID.recordName] = data
        }
    }

    private func systemFields(of name: String) -> Data? {
        lock.withLock {
            loadSystemFieldsLocked()
            return systemFields[name]
        }
    }

    private func forgetSystemFields(of name: String? = nil) {
        lock.withLock {
            loadSystemFieldsLocked()
            if let name { systemFields[name] = nil } else { systemFields = [:] }
        }
        saveSystemFields()
    }

    private func loadSystemFieldsLocked() {
        guard !systemFieldsLoaded else { return }
        systemFieldsLoaded = true
        guard let data = try? Data(contentsOf: systemFieldsURL),
            let stored = try? PropertyListDecoder().decode([String: Data].self, from: data)
        else { return }
        systemFields = stored
    }

    private func saveSystemFields() {
        let data = lock.withLock { try? PropertyListEncoder().encode(systemFields) }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: systemFieldsURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func removeAsset(of record: CKRecord) {
        if let url = (record[CloudKitRecordMapping.envelopeAssetField] as? CKAsset)?.fileURL,
            url.path.hasPrefix(assetDirectory.path)
        {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Errors

    static func map(_ error: any Error) -> SyncTransportError {
        if let error = error as? SyncTransportError { return error }
        guard let error = error as? CKError else { return .other }
        switch error.code {
        case .notAuthenticated, .accountTemporarilyUnavailable: return .noAccount
        case .quotaExceeded: return .quotaExceeded
        case .zoneNotFound, .userDeletedZone: return .zoneMissing
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy,
            .operationCancelled:
            return .network
        default: return .other
        }
    }
}

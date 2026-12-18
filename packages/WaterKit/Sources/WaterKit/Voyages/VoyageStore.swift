import Foundation

public struct Voyage: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public fileprivate(set) var legs: [VoyageLeg] = []
    /// Log entries, oldest first. Index version 1 has none.
    public fileprivate(set) var log: [VoyageLogEntry] = []

    init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }

    /// The same voyage under another name.
    fileprivate func renamed(_ name: String) -> Voyage {
        var voyage = Voyage(id: id, name: name)
        voyage.legs = legs
        voyage.log = log
        return voyage
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, legs, log
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        legs = try container.decode([VoyageLeg].self, forKey: .legs)
        log = try container.decodeIfPresent([VoyageLogEntry].self, forKey: .log) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(legs, forKey: .legs)
        // Omitted when empty, so a library without log entries stays version 1.
        if !log.isEmpty { try container.encode(log, forKey: .log) }
    }
}

public struct VoyageLeg: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let startedAt: TimeInterval
    public fileprivate(set) var endedAt: TimeInterval?
    public fileprivate(set) var endingGap: VoyageGap?
}

/// Single-owner, device-local Voyage storage. The index is replaced atomically at
/// lifecycle transitions. Each leg has its own newline-delimited position journal
/// so recording never rewrites the accumulated track.
public struct VoyageStore {
    public enum StoreError: LocalizedError {
        case emptyName, unknownVoyage, activeLegExists, noActiveLeg, captureStopped, unsupportedVersion, clockBehind
        case emptyLogEntry, unknownLogEntry, unfinishedLeg

        public var errorDescription: String? {
            switch self {
            case .emptyName: "Enter a voyage name."
            case .unknownVoyage: "This voyage could not be found."
            case .activeLegExists: "End the active leg before starting another."
            case .noActiveLeg: "There is no active leg."
            case .captureStopped: "Resume the active leg to record positions."
            case .unsupportedVersion: "This version of MadeGood cannot open the voyage library."
            case .clockBehind:
                "The iPhone clock is behind the last recorded position. Check Date & Time before resuming."
            case .emptyLogEntry: "Add a note or a reading to the log entry."
            case .unknownLogEntry: "This log entry could not be found."
            case .unfinishedLeg: "Only a finished leg can be added."
            }
        }
    }

    /// Version 1: voyages and legs. Version 2 (#292) adds each voyage's `log`. Version 3
    /// (#122) adds a log entry's `kind`. A library is written at the lowest version that
    /// holds it, so older builds still open what they can read in full.
    private struct Index: Codable {
        var version = 1
        var voyages: [Voyage] = []

        static let supportedVersions = 1...3

        var versionToWrite: Int {
            if voyages.contains(where: { $0.log.contains { $0.kind != nil } }) { return 3 }
            return voyages.contains { !$0.log.isEmpty } ? 2 : 1
        }
    }

    private let root: URL
    private var index: Index
    private var sampling: VoyageSampling?
    public private(set) var activeLastFix: VoyagePosition?
    public private(set) var activeLatestGap: VoyageGap?
    public private(set) var activeFixCount = 0
    /// The voyage whose legs start and end by themselves, and where it stands (#216):
    /// `auto-legs.json` beside the index. Nil when no voyage does.
    public private(set) var autoLegs: VoyageAutoLegs.State?

    public var voyages: [Voyage] { index.voyages }

    public var activeVoyage: Voyage? {
        voyages.first { voyage in
            guard let leg = voyage.legs.last else { return false }
            return leg.endedAt == nil
        }
    }

    public var activeLeg: VoyageLeg? { activeVoyage?.legs.last }

    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            let data = try Data(contentsOf: root.appendingPathComponent("index.json"))
            index = try JSONDecoder().decode(Index.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            index = Index()
        }
        guard Index.supportedVersions.contains(index.version) else { throw StoreError.unsupportedVersion }
        if let leg = activeLeg { try recoverTrack(for: leg) }
        autoLegs = Self.readAutoLegs(at: autoLegsURL, voyages: index.voyages)
    }

    /// Starts, updates or (with nil) stops a voyage's legs starting and ending by
    /// themselves. The file is replaced atomically.
    public mutating func setAutoLegs(_ state: VoyageAutoLegs.State?) throws {
        guard state != autoLegs else { return }
        if let state {
            guard voyages.contains(where: { $0.id == state.voyageID }) else { throw StoreError.unknownVoyage }
            let file = AutoLegsFile(version: 1, state: state)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(file).write(to: autoLegsURL, options: Self.writeOptions)
        } else {
            do {
                try FileManager.default.removeItem(at: autoLegsURL)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
        autoLegs = state
    }

    /// `auto-legs.json`: version 1, with the state's fields beside it.
    private struct AutoLegsFile: Codable {
        var version: Int
        var state: VoyageAutoLegs.State

        private enum CodingKeys: String, CodingKey { case version }

        init(version: Int, state: VoyageAutoLegs.State) {
            self.version = version
            self.state = state
        }

        init(from decoder: Decoder) throws {
            version = try decoder.container(keyedBy: CodingKeys.self).decode(Int.self, forKey: .version)
            state = try VoyageAutoLegs.State(from: decoder)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try state.encode(to: encoder)
        }
    }

    private var autoLegsURL: URL { root.appendingPathComponent("auto-legs.json") }

    /// The saved state, or nil when there is none, it can't be read (or is another
    /// version's), or it names a voyage the index doesn't have. Legs then start and end by
    /// hand, which loses nothing recorded.
    private static func readAutoLegs(at url: URL, voyages: [Voyage]) -> VoyageAutoLegs.State? {
        guard let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(AutoLegsFile.self, from: data), file.version == 1,
            voyages.contains(where: { $0.id == file.state.voyageID })
        else { return nil }
        return file.state
    }

    @discardableResult
    public mutating func createVoyage(named name: String) throws -> Voyage {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw StoreError.emptyName }
        let voyage = Voyage(id: UUID(), name: trimmedName)
        var next = index
        next.voyages.insert(voyage, at: 0)
        try save(next)
        return voyage
    }

    @discardableResult
    public mutating func startLeg(in voyageID: UUID, at time: TimeInterval) throws -> VoyageLeg {
        guard activeLeg == nil else { throw StoreError.activeLegExists }
        guard let voyageIndex = voyages.firstIndex(where: { $0.id == voyageID }) else { throw StoreError.unknownVoyage }
        let leg = VoyageLeg(id: UUID(), startedAt: time)
        var next = index
        next.voyages[voyageIndex].legs.append(leg)
        try save(next)
        activeFixCount = 0
        activeLastFix = nil
        activeLatestGap = nil
        sampling = VoyageSampling(startedAt: time, acceptsFrom: time, lastSaved: nil, interrupted: false)
        return leg
    }

    public mutating func resumeLeg(at time: TimeInterval, acceptQueuedPositions: Bool = false) throws {
        guard let leg = activeLeg else { throw StoreError.noActiveLeg }
        try recoverTrack(for: leg)
        guard time + 1 >= (activeLastFix?.timestamp ?? leg.startedAt) else { throw StoreError.clockBehind }
        sampling = VoyageSampling(
            startedAt: leg.startedAt, acceptsFrom: acceptQueuedPositions ? leg.startedAt : max(time, leg.startedAt),
            lastSaved: activeLastFix, interrupted: true)
    }

    /// Core Location can suspend updates while it knows the device is stationary.
    public mutating func setStationaryPause(_ paused: Bool) {
        let hasFix = sampling?.lastSeen != nil
        sampling?.stationaryPause = paused && hasFix
    }

    public mutating func interruptCapture() {
        sampling?.interrupted = true
    }

    /// Returns true for a fresh usable position, including positions skipped by sampling.
    @discardableResult
    public mutating func record(
        _ position: VoyagePosition?, isStationary: Bool? = nil, receivedAt: TimeInterval? = nil
    ) throws -> Bool {
        guard let leg = activeLeg else { throw StoreError.noActiveLeg }
        guard var sampling else { throw StoreError.captureStopped }
        if let receivedAt, receivedAt + 1 < sampling.lastCoverage { throw StoreError.clockBehind }
        guard let position, receivedAt.map({ position.timestamp <= $0 + 1 }) ?? true else {
            if isStationary == false {
                sampling.stationaryPause = false
                self.sampling = sampling
            }
            return false
        }
        let previousTime = sampling.lastSeen
        let point = sampling.ingest(position, isStationary: isStationary)
        if let point {
            do {
                try append(point, to: leg)
            } catch {
                // Reload the committed prefix on Resume or End, even if rollback failed.
                self.sampling = nil
                throw error
            }
            activeFixCount += 1
            activeLastFix = position
            if let gap = point.gapBefore { activeLatestGap = gap }
        }
        self.sampling = sampling
        return sampling.lastSeen != previousTime
    }

    /// Ends the active leg at `time` (or its last fix, if later). With `stoppingAutoLegs`,
    /// as when it is ended by hand, its voyage's legs stop starting and ending by
    /// themselves first (`setAutoLegs(nil)`): a crash between the two writes leaves the leg
    /// recording, never a voyage watched again after the person ended it. If ending it then
    /// fails, the auto state is restored.
    @discardableResult
    public mutating func endLeg(at time: TimeInterval, stoppingAutoLegs: Bool = false) throws -> VoyageLeg {
        guard activeLeg != nil else { throw StoreError.noActiveLeg }
        guard stoppingAutoLegs, let auto = autoLegs else { return try endLegNow(at: time) }
        try setAutoLegs(nil)
        do {
            return try endLegNow(at: time)
        } catch {
            try? setAutoLegs(auto)
            throw error
        }
    }

    private mutating func endLegNow(at time: TimeInterval) throws -> VoyageLeg {
        guard let leg = activeLeg else { throw StoreError.noActiveLeg }
        if sampling == nil { try recoverTrack(for: leg) }
        let coverage =
            sampling
            ?? VoyageSampling(
                startedAt: leg.startedAt, acceptsFrom: leg.startedAt, lastSaved: activeLastFix, interrupted: true)
        let endedAt = max(time, leg.startedAt, coverage.lastSeen ?? activeLastFix?.timestamp ?? leg.startedAt)
        return try finishLeg(at: endedAt, endingGap: coverage.gap(until: endedAt))
    }

    /// Ends the active leg at an arrival detected at `time`, the first fix of the stop
    /// (`VoyageAutoLegs`), so the leg ends where the boat stopped. No capture gap ends it:
    /// the fixes that confirmed the arrival covered the stop. The index is saved first; the
    /// fixes the journal holds after the end, all at the stop, are then removed. Reading a
    /// leg ignores any after its end, so a crash before they go loses nothing.
    @discardableResult
    public mutating func endLeg(arrivedAt time: TimeInterval) throws -> VoyageLeg {
        guard let leg = activeLeg else { throw StoreError.noActiveLeg }
        let finished = try finishLeg(at: max(time, leg.startedAt), endingGap: nil)
        if let end = finished.endedAt { try? truncateJournal(of: finished, after: end) }
        return finished
    }

    private mutating func finishLeg(at endedAt: TimeInterval, endingGap: VoyageGap?) throws -> VoyageLeg {
        guard let voyage = activeVoyage, let leg = activeLeg,
            let voyageIndex = voyages.firstIndex(where: { $0.id == voyage.id })
        else { throw StoreError.noActiveLeg }
        var finished = leg
        finished.endedAt = endedAt
        finished.endingGap = endingGap
        var next = index
        next.voyages[voyageIndex].legs[next.voyages[voyageIndex].legs.count - 1] = finished
        try save(next)
        sampling = nil
        activeFixCount = 0
        activeLastFix = nil
        activeLatestGap = nil
        return finished
    }

    /// Adds a log entry to a voyage, keeping the log in time order. `recounted` are later
    /// entries whose reefs change with it (`VoyageQuickLog.reefCounts`): their counts are
    /// set in place, in the same write, so the log never holds the entry without them and
    /// entries made at the same time keep their order.
    public mutating func addLogEntry(
        _ entry: VoyageLogEntry, to voyageID: UUID, recounted: [VoyageLogEntry] = []
    ) throws {
        guard !entry.isEmpty else { throw StoreError.emptyLogEntry }
        guard let voyageIndex = voyages.firstIndex(where: { $0.id == voyageID }) else { throw StoreError.unknownVoyage }
        var next = index
        var log = next.voyages[voyageIndex].log
        for later in recounted {
            guard let laterIndex = log.firstIndex(where: { $0.id == later.id }) else { throw StoreError.unknownLogEntry }
            log[laterIndex].fields.reefs = later.fields.reefs
        }
        log.insert(entry, at: log.lastIndex { $0.time <= entry.time }.map { $0 + 1 } ?? 0)
        next.voyages[voyageIndex].log = log
        try save(next)
    }

    /// Replaces a log entry with the same ID. The transcript of a spoken entry is kept.
    public mutating func updateLogEntry(_ entry: VoyageLogEntry, in voyageID: UUID) throws {
        guard !entry.isEmpty else { throw StoreError.emptyLogEntry }
        guard let voyageIndex = voyages.firstIndex(where: { $0.id == voyageID }) else { throw StoreError.unknownVoyage }
        var log = voyages[voyageIndex].log
        guard let entryIndex = log.firstIndex(where: { $0.id == entry.id }) else { throw StoreError.unknownLogEntry }
        var updated = entry
        updated.transcript = log[entryIndex].transcript
        log.remove(at: entryIndex)
        log.insert(updated, at: log.lastIndex { $0.time <= updated.time }.map { $0 + 1 } ?? 0)
        var next = index
        next.voyages[voyageIndex].log = log
        try save(next)
    }

    public mutating func deleteLogEntry(_ entryID: UUID, in voyageID: UUID) throws {
        guard let voyageIndex = voyages.firstIndex(where: { $0.id == voyageID }) else { throw StoreError.unknownVoyage }
        guard voyages[voyageIndex].log.contains(where: { $0.id == entryID }) else { throw StoreError.unknownLogEntry }
        var next = index
        next.voyages[voyageIndex].log.removeAll { $0.id == entryID }
        try save(next)
    }

    // MARK: Device sync

    /// Writes a voyage from another device (#123): adds it, or renames this one. Its legs
    /// and log stay as they are here.
    public mutating func putVoyage(id: UUID, name: String) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw StoreError.emptyName }
        var next = index
        if let voyageIndex = next.voyages.firstIndex(where: { $0.id == id }) {
            guard next.voyages[voyageIndex].name != trimmedName else { return }
            next.voyages[voyageIndex] = next.voyages[voyageIndex].renamed(trimmedName)
        } else {
            Self.ensureVoyage(id: id, name: trimmedName, in: &next)
        }
        try save(next)
    }

    /// Writes a finished leg from another device and its saved fixes (#123), adding its
    /// voyage (named `voyageName`) if this device doesn't have it. A leg this device already
    /// has is left as it is: a finished leg never changes. The leg goes among the voyage's
    /// legs by start time, always before a leg recording here, which stays the last. Its
    /// journal is written before the index, so the index never names a leg without fixes.
    /// Returns whether it was added.
    @discardableResult
    public mutating func insertFinishedLeg(
        _ leg: VoyageLeg, track: [VoyageTrackPoint], voyageID: UUID, voyageName: String
    ) throws -> Bool {
        guard let end = leg.endedAt, end >= leg.startedAt else { throw StoreError.unfinishedLeg }
        guard !voyages.contains(where: { $0.legs.contains { $0.id == leg.id } }) else { return false }
        var next = index
        Self.ensureVoyage(id: voyageID, name: voyageName, in: &next)
        guard let voyageIndex = next.voyages.firstIndex(where: { $0.id == voyageID }) else {
            throw StoreError.unknownVoyage
        }
        var data = Data()
        for point in track { data.append(try RawFormat.line(point)) }
        try data.write(to: journal(for: leg), options: Self.writeOptions)
        var legs = next.voyages[voyageIndex].legs
        let recording = legs.last.map { $0.endedAt == nil } ?? false
        let finishedCount = recording ? legs.count - 1 : legs.count
        let position = legs[..<finishedCount].lastIndex { $0.startedAt <= leg.startedAt }.map { $0 + 1 } ?? 0
        legs.insert(leg, at: position)
        next.voyages[voyageIndex].legs = legs
        try save(next)
        return true
    }

    /// Writes a log entry from another device (#123): replaces the entry with its ID, in
    /// whichever voyage holds it, or adds it to voyage `voyageID` (added, named
    /// `voyageName`, if this device doesn't have it), keeping the log in time order.
    public mutating func putLogEntry(_ entry: VoyageLogEntry, voyageID: UUID, voyageName: String) throws {
        var next = index
        for voyageIndex in next.voyages.indices {
            next.voyages[voyageIndex].log.removeAll { $0.id == entry.id }
        }
        Self.ensureVoyage(id: voyageID, name: voyageName, in: &next)
        guard let voyageIndex = next.voyages.firstIndex(where: { $0.id == voyageID }) else {
            throw StoreError.unknownVoyage
        }
        var log = next.voyages[voyageIndex].log
        log.insert(entry, at: log.lastIndex { $0.time <= entry.time }.map { $0 + 1 } ?? 0)
        next.voyages[voyageIndex].log = log
        try save(next)
    }

    /// Removes the log entry with this ID from whichever voyage holds it (#123). Returns
    /// whether there was one.
    @discardableResult
    public mutating func removeLogEntry(_ entryID: UUID) throws -> Bool {
        guard voyages.contains(where: { $0.log.contains { $0.id == entryID } }) else { return false }
        var next = index
        for voyageIndex in next.voyages.indices {
            next.voyages[voyageIndex].log.removeAll { $0.id == entryID }
        }
        try save(next)
        return true
    }

    /// Adds an empty voyage to `index` if it has none with this ID, newest first as
    /// `createVoyage` adds them. A blank name becomes "Voyage".
    private static func ensureVoyage(id: UUID, name: String, in index: inout Index) {
        guard !index.voyages.contains(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        index.voyages.insert(Voyage(id: id, name: trimmed.isEmpty ? "Voyage" : trimmed), at: 0)
    }

    /// The leg's saved fixes: none after its end (an arrival's, left by a crash before
    /// they were removed).
    public func track(for leg: VoyageLeg) throws -> [VoyageTrackPoint] {
        let points = try readTrack(for: leg).points
        guard let end = leg.endedAt else { return points }
        return points.filter { $0.position.timestamp <= end }
    }

    private mutating func save(_ next: Index) throws {
        var next = next
        next.version = next.versionToWrite
        try JSONEncoder().encode(next).write(to: root.appendingPathComponent("index.json"), options: Self.writeOptions)
        index = next
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
            [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
            [.atomic]
        #endif
    }

    private func journal(for leg: VoyageLeg) -> URL {
        root.appendingPathComponent("\(leg.id.uuidString.lowercased()).ndjson")
    }

    private func readTrack(for leg: VoyageLeg) throws -> (points: [VoyageTrackPoint], committedBytes: Int, bytes: Int) {
        let data: Data
        do {
            data = try Data(contentsOf: journal(for: leg))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ([], 0, 0)
        }
        // The newline is the commit marker. Never bridge a torn tail into a new record.
        let committed = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        let decoder = JSONDecoder()
        let points = try data.prefix(committed).split(separator: 0x0A).map {
            try decoder.decode(VoyageTrackPoint.self, from: Data($0))
        }
        return (points, committed, data.count)
    }

    /// Truncates the leg's journal after its last point at or before `time` (and any torn
    /// tail).
    private func truncateJournal(of leg: VoyageLeg, after time: TimeInterval) throws {
        let data: Data
        do {
            data = try Data(contentsOf: journal(for: leg))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        let decoder = JSONDecoder()
        var kept = data.startIndex
        while let newline = data[kept...].firstIndex(of: 0x0A) {
            let point = try decoder.decode(VoyageTrackPoint.self, from: data[kept..<newline])
            guard point.position.timestamp <= time else { break }
            kept = newline + 1
        }
        if kept < data.endIndex {
            let handle = try FileHandle(forWritingTo: journal(for: leg))
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(kept - data.startIndex))
            try handle.synchronize()
        }
    }

    private mutating func recoverTrack(for leg: VoyageLeg) throws {
        let track = try readTrack(for: leg)
        if track.committedBytes < track.bytes {
            let handle = try FileHandle(forWritingTo: journal(for: leg))
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(track.committedBytes))
            try handle.synchronize()
        }
        activeFixCount = track.points.count
        activeLastFix = track.points.last?.position
        activeLatestGap = track.points.last { $0.gapBefore != nil }?.gapBefore
    }

    private func append(_ point: VoyageTrackPoint, to leg: VoyageLeg) throws {
        let data = try RawFormat.line(point)
        let url = journal(for: leg)
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: Self.writeOptions)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let start = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? handle.truncate(atOffset: start)
            throw error
        }
    }
}

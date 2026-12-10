import AppIntents
import CoreSpotlight
import Foundation
import WaterKit

/// A session in History, as Siri, Shortcuts and Spotlight see it (#293). It holds the
/// summary only: the sport, the day it started (no time), distance, total and moving time.
/// No position, route, place, name or notes. Opening one shows its session detail.
///
/// Apple Intelligence's assistant schemas have no workout or fitness domain in the iOS 27.2
/// SDK, so this is a plain `AppEntity`. Records (#249) can add their own entity beside this
/// one, with a query over `SessionCatalog`, and a `records` property here once they ship.
struct SessionEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Session", numericFormat: "\(placeholder: .int) sessions")
    static let defaultQuery = SessionEntityQuery()

    let id: UUID

    @Property(title: "Sport")
    var sport: SportOption

    /// The day it started, in a display form ("Dec 3, 2026"); never the time of day.
    @Property(title: "Date")
    var date: String

    @Property(title: "Distance")
    var distance: Measurement<UnitLength>

    @Property(title: "Duration")
    var duration: Measurement<UnitDuration>

    @Property(title: "Moving Time")
    var movingTime: Measurement<UnitDuration>

    /// The distance in the sport's display units ("12.4 nm").
    let distanceText: String

    init(_ session: SessionDigest, display: LiveDisplay, calendar: Calendar = .current, locale: Locale = .current) {
        id = session.id
        distanceText = display.distance(session.distance)
        sport = SportOption(session.sport)
        date = Self.dateText(session.startedAt, calendar: calendar, locale: locale)
        // SI inside; Shortcuts converts a measurement for the person's locale.
        distance = Measurement(value: session.distance, unit: .meters)
        duration = Measurement(value: session.duration, unit: .seconds)
        movingTime = Measurement(value: session.movingTime, unit: .seconds)
    }

    /// The sport, with the date and distance under it. Spotlight indexes this and nothing
    /// else, so it must never gain a position, place, name or notes.
    var displayRepresentation: DisplayRepresentation {
        let option = SportOption.caseDisplayRepresentations[sport]
        return DisplayRepresentation(
            title: "\(sport.sport.displayName)", subtitle: "\(date) · \(distanceText)", image: option?.image)
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.title = sport.sport.displayName
        attributes.contentDescription = "\(date) · \(distanceText)"
        attributes.keywords = [sport.sport.displayName] + ActivityOption.keywords(for: sport.sport)
        return attributes
    }

    static func dateText(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }
}

extension SessionEntity {
    /// In the units the user set for the session's sport.
    init(_ session: SessionDigest) {
        self.init(session, display: UserSettings.display(for: session.sport))
    }
}

/// Finds sessions for Siri and Shortcuts: by ID (Spotlight, saved shortcuts), the recent
/// ones as suggestions, and by sport name ("kayak", "paddle").
struct SessionEntityQuery: EntityStringQuery {
    /// How many recent sessions Shortcuts suggests.
    static let suggestionCount = 10

    var catalog: SessionCatalog = .live

    init() {}

    init(catalog: SessionCatalog) {
        self.catalog = catalog
    }

    func entities(for identifiers: [UUID]) async throws -> [SessionEntity] {
        catalog.sessions(ids: identifiers).map(SessionEntity.init)
    }

    func suggestedEntities() async throws -> [SessionEntity] {
        catalog.sessions(limit: Self.suggestionCount).map(SessionEntity.init)
    }

    func entities(matching string: String) async throws -> [SessionEntity] {
        guard let sports = ActivityOption.sports(matching: string) else { return [] }
        return catalog.sessions(matching: SessionFilter(sports: sports), limit: Self.suggestionCount)
            .map(SessionEntity.init)
    }
}

extension SportOption {
    init(_ sport: Sport) {
        self = SportOption(rawValue: sport.rawValue) ?? .sailing
    }
}

/// Where Spotlight's sessions go: Core Spotlight in the app, a stand-in in tests.
protocol SessionSpotlightIndex: Sendable {
    func index(_ sessions: [SessionEntity]) async throws
    func remove(_ ids: [UUID]) async throws
}

struct CoreSpotlightSessionIndex: SessionSpotlightIndex {
    func index(_ sessions: [SessionEntity]) async throws {
        try await CSSearchableIndex.default().indexAppEntities(sessions)
    }

    func remove(_ ids: [UUID]) async throws {
        try await CSSearchableIndex.default().deleteAppEntities(identifiedBy: ids, ofType: SessionEntity.self)
    }
}

/// Keeps Spotlight's sessions in step with History. Spotlight holds only what
/// `SessionEntity.attributeSet` gives it: the sport, date and distance.
///
/// A session counts as indexed or removed only once Spotlight confirms it, so a removal that
/// fails (Spotlight unavailable) is tried again on the next update. The IDs Spotlight holds
/// are saved (IDs only), so a later launch removes the sessions deleted since, or whose
/// removal never went through, without clearing everything else first.
@MainActor
final class SessionSpotlight {
    static let shared = SessionSpotlight(
        index: CoreSpotlightSessionIndex(),
        savedIDs: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpotlightSessions.json"),
        isEnabled: DemoOffWater.storage == nil && RecordingStore.demoNamespace == nil
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)

    struct Changes: Equatable {
        var index: [SessionDigest] = []
        var remove: [UUID] = []
    }

    private let index: any SessionSpotlightIndex
    private let savedIDs: URL
    /// Demo libraries and unit tests never touch the real index.
    private let isEnabled: Bool
    /// What Spotlight confirmed it holds: a session's digest, or nil for one an earlier launch
    /// indexed (its contents unknown here).
    private var confirmed: [UUID: SessionDigest?]?
    private var work: Task<Void, Never>?

    init(index: any SessionSpotlightIndex, savedIDs: URL, isEnabled: Bool = true) {
        self.index = index
        self.savedIDs = savedIDs
        self.isEnabled = isEnabled
    }

    /// What to send Spotlight for History's current items: analyzed sessions that are new or
    /// changed, and the removal of sessions no longer in History (deleted). A session still in
    /// History but between analyses (a trim being applied) stays indexed as it was.
    nonisolated static func changes(
        indexed: [UUID: SessionDigest?], inHistory: Set<UUID>, analyzed: [SessionDigest]
    ) -> Changes {
        Changes(
            index: analyzed.filter { session in
                guard inHistory.contains(session.id) else { return false }
                if case .some(.some(let known)) = indexed[session.id] { return known != session }
                return true
            },
            remove: indexed.keys.filter { !inHistory.contains($0) }.sorted { $0.uuidString < $1.uuidString })
    }

    func update(_ items: [SessionLibrary.Item]) {
        update(
            inHistory: Set(items.compactMap { $0.entry.meta?.sessionId }),
            analyzed: items.compactMap { SessionDigest(entry: $0.entry, summary: $0.summary) })
    }

    /// Updates run one after another; the task ends when this one has.
    @discardableResult
    func update(inHistory: Set<UUID>, analyzed: [SessionDigest]) -> Task<Void, Never>? {
        guard isEnabled else { return nil }
        let previous = work
        let task = Task {
            await previous?.value
            await sync(inHistory: inHistory, analyzed: analyzed)
        }
        work = task
        return task
    }

    private func sync(inHistory: Set<UUID>, analyzed: [SessionDigest]) async {
        var confirmed = self.confirmed ?? loadSavedIDs()
        let changes = Self.changes(indexed: confirmed, inHistory: inHistory, analyzed: analyzed)
        if !changes.remove.isEmpty {
            do {
                try await index.remove(changes.remove)
                for id in changes.remove { confirmed[id] = nil }
            } catch {
                print("SessionSpotlight: could not remove sessions; will try again: \(error)")
            }
        }
        if !changes.index.isEmpty {
            do {
                try await index.index(changes.index.map(SessionEntity.init))
                for session in changes.index { confirmed[session.id] = .some(session) }
            } catch {
                print("SessionSpotlight: could not index sessions: \(error)")
            }
        }
        self.confirmed = confirmed
        if !changes.remove.isEmpty || !changes.index.isEmpty { save(Set(confirmed.keys)) }
    }

    private func loadSavedIDs() -> [UUID: SessionDigest?] {
        guard let data = try? Data(contentsOf: savedIDs),
            let ids = try? JSONDecoder().decode([UUID].self, from: data)
        else { return [:] }
        return Dictionary(ids.map { ($0, nil) }, uniquingKeysWith: { first, _ in first })
    }

    private func save(_ ids: Set<UUID>) {
        do {
            try FileManager.default.createDirectory(
                at: savedIDs.deletingLastPathComponent(), withIntermediateDirectories: true)
            let sorted = ids.sorted { $0.uuidString < $1.uuidString }
            try JSONEncoder().encode(sorted).write(to: savedIDs, options: .atomic)
        } catch {
            print("SessionSpotlight: could not save the indexed sessions: \(error)")
        }
    }
}

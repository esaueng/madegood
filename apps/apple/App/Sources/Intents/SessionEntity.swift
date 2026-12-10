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

/// Keeps Spotlight's sessions in step with History. Spotlight holds only what
/// `SessionEntity.attributeSet` gives it: the sport, date and distance.
@MainActor
final class SessionSpotlight {
    static let shared = SessionSpotlight()

    struct Changes: Equatable {
        var index: [SessionDigest] = []
        var remove: [UUID] = []
    }

    /// What this process last sent to Spotlight.
    private var indexed: [UUID: SessionDigest] = [:]
    private var clearedEarlierIndex = false
    private var work: Task<Void, Never>?

    /// Demo libraries and unit tests never touch the index.
    private let isEnabled: Bool = {
        DemoOffWater.storage == nil && RecordingStore.demoNamespace == nil
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }()

    /// What to send Spotlight for History's current items: analyzed sessions that are new or
    /// changed, and the removal of sessions no longer in History (deleted). A session still in
    /// History but between analyses (a trim being applied) stays indexed as it was.
    nonisolated static func changes(
        indexed: [UUID: SessionDigest], inHistory: Set<UUID>, analyzed: [SessionDigest]
    ) -> Changes {
        Changes(
            index: analyzed.filter { inHistory.contains($0.id) && indexed[$0.id] != $0 },
            remove: indexed.keys.filter { !inHistory.contains($0) }.sorted { $0.uuidString < $1.uuidString })
    }

    func update(_ items: [SessionLibrary.Item]) {
        guard isEnabled else { return }
        let inHistory = Set(items.compactMap { $0.entry.meta?.sessionId })
        let analyzed = items.compactMap { SessionDigest(entry: $0.entry, summary: $0.summary) }
        let changes = Self.changes(indexed: indexed, inHistory: inHistory, analyzed: analyzed)
        let clearFirst = !clearedEarlierIndex
        guard clearFirst || !changes.index.isEmpty || !changes.remove.isEmpty else { return }
        clearedEarlierIndex = true
        for id in changes.remove { indexed[id] = nil }
        for session in changes.index { indexed[session.id] = session }
        let entities = changes.index.map(SessionEntity.init)
        let previous = work
        work = Task {
            await previous?.value
            let index = CSSearchableIndex.default()
            do {
                // Once per launch, drop whatever an earlier run left (a delete it never got
                // to remove), then index History afresh as it is analyzed.
                if clearFirst {
                    try await index.deleteAppEntities(ofType: SessionEntity.self)
                } else if !changes.remove.isEmpty {
                    try await index.deleteAppEntities(identifiedBy: changes.remove, ofType: SessionEntity.self)
                }
                if !entities.isEmpty { try await index.indexAppEntities(entities) }
            } catch {
                print("SessionSpotlight: could not update the index: \(error)")
            }
        }
    }
}

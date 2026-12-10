import AppIntents
import CoreSpotlight
import Foundation
import UIKit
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
    /// Removes every session this app indexed.
    func removeAll() async throws
}

struct CoreSpotlightSessionIndex: SessionSpotlightIndex {
    func index(_ sessions: [SessionEntity]) async throws {
        try await CSSearchableIndex.default().indexAppEntities(sessions)
    }

    func remove(_ ids: [UUID]) async throws {
        try await CSSearchableIndex.default().deleteAppEntities(identifiedBy: ids, ofType: SessionEntity.self)
    }

    func removeAll() async throws {
        try await CSSearchableIndex.default().deleteAppEntities(ofType: SessionEntity.self)
    }
}

/// The IDs of the sessions that may be in Spotlight (IDs only, nothing else about them).
/// An ID is written before Spotlight is asked to index the session and dropped only after
/// Spotlight confirms its removal, so a stop at any point leaves at most an ID to remove
/// again, never a session Spotlight holds that the list doesn't name. Not backed up: it
/// describes this device's index.
///
/// Spotlight's own batch client state can't hold it: it is limited to 250 bytes, and batches
/// cover `CSSearchableItem`s on a named index, not App Entities in the default one.
struct SpotlightManifest: Sendable {
    enum Contents: Equatable {
        case ids(Set<UUID>)
        /// Never written, or not a list (damaged): what Spotlight holds is unknown.
        case unknown
        /// There but unreadable for now (file protection before the first unlock, a permission
        /// error): try again later rather than start over.
        case unavailable
    }

    let url: URL

    func load() -> Contents {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .unknown
        } catch {
            return FileManager.default.fileExists(atPath: url.path) ? .unavailable : .unknown
        }
        guard let ids = try? JSONDecoder().decode([UUID].self, from: data) else { return .unknown }
        return .ids(Set(ids))
    }

    func save(_ ids: Set<UUID>) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ids.sorted { $0.uuidString < $1.uuidString }).write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try file.setResourceValues(values)
    }
}

/// Keeps the app running briefly in the background while Spotlight work is under way.
protocol BackgroundActivity: Sendable {
    /// Starts an activity; `expired` runs if iOS ends it first.
    @MainActor func begin(expired: @escaping @MainActor @Sendable () -> Void) -> Int
    @MainActor func end(_ id: Int)
}

struct UIKitBackgroundActivity: BackgroundActivity {
    @MainActor func begin(expired: @escaping @MainActor @Sendable () -> Void) -> Int {
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "Spotlight sessions") {
            MainActor.assumeIsolated { expired() }
        }
        return task.rawValue
    }

    @MainActor func end(_ id: Int) {
        let task = UIBackgroundTaskIdentifier(rawValue: id)
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }
}

/// Keeps Spotlight's sessions in step with History. Spotlight holds only what
/// `SessionEntity.attributeSet` gives it: the sport, date and distance.
///
/// Each pass reads History as it is at that moment (not when the pass was asked for):
/// it removes every listed session History no longer has (removal is safe to repeat), then
/// indexes analyzed sessions that History has now. Passes run one at a time and coalesce. A
/// pass that fails is tried again with backoff, and again when the app comes to the front.
/// When the list of indexed sessions is missing or damaged, a pass first removes all of this
/// app's sessions from Spotlight and indexes History afresh; when it is only unreadable for
/// now, the pass waits for it.
///
/// While a pass runs or a retry waits, the app holds a background task, so work started just
/// before it leaves the screen can finish. iOS ends that after about 30 seconds: if Spotlight
/// is still failing when the app is suspended, the next launch or return to the front cleans
/// up (only a deleted session's sport, date and distance can linger until then).
@MainActor
final class SessionSpotlight {
    static let shared = SessionSpotlight(
        index: CoreSpotlightSessionIndex(),
        manifest: SpotlightManifest(
            url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SpotlightSessions.json")),
        membership: { SessionCatalog.liveMembership() },
        background: UIKitBackgroundActivity(),
        isEnabled: DemoOffWater.storage == nil && RecordingStore.demoNamespace == nil
            && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)

    /// 5 s, 10 s, 20 s … up to 10 minutes between attempts.
    nonisolated static func backoff(attempt: Int) -> Duration {
        .seconds(min(600, 5 << min(max(attempt - 1, 0), 7)))
    }

    private let index: any SessionSpotlightIndex
    private let manifest: SpotlightManifest
    /// The session IDs in History right now.
    private let membership: @Sendable () -> Set<UUID>
    private let retryDelay: @Sendable (Int) -> Duration
    private let background: (any BackgroundActivity)?
    private let isEnabled: Bool

    /// The latest analysis of each session History listed.
    private var analyzed: [UUID: SessionDigest] = [:]
    /// The manifest's IDs, once loaded (and, if unknown, once Spotlight was cleared).
    private var listed: Set<UUID>?
    /// What Spotlight confirmed indexing during this launch.
    private var indexed: [UUID: SessionDigest] = [:]
    private var needsPass = false
    private var worker: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var failures = 0
    /// Spotlight was cleared after the list was found missing or damaged, but the new, empty
    /// list isn't written yet: a retry writes it without clearing Spotlight again.
    private var clearedAwaitingList = false
    private var activity: Int?

    init(
        index: any SessionSpotlightIndex, manifest: SpotlightManifest,
        membership: @escaping @Sendable () -> Set<UUID>,
        retryDelay: @escaping @Sendable (Int) -> Duration = SessionSpotlight.backoff(attempt:),
        background: (any BackgroundActivity)? = nil,
        isEnabled: Bool = true
    ) {
        self.index = index
        self.manifest = manifest
        self.membership = membership
        self.retryDelay = retryDelay
        self.background = background
        self.isEnabled = isEnabled
    }

    func update(_ items: [SessionLibrary.Item]) {
        update(
            analyzed: items.compactMap { SessionDigest(entry: $0.entry, summary: $0.summary) },
            listed: Set(items.compactMap { $0.entry.meta?.sessionId }))
    }

    /// History's latest analyses. `listed` are the sessions History showed; a session between
    /// analyses (a trim being applied) keeps its earlier digest.
    func update(analyzed digests: [SessionDigest], listed ids: Set<UUID>) {
        guard isEnabled else { return }
        analyzed = analyzed.filter { ids.contains($0.key) }
        for digest in digests { analyzed[digest.id] = digest }
        requestPass()
    }

    /// Runs a pass soon: on a change, at launch, and when the app comes to the front.
    func requestPass() {
        guard isEnabled else { return }
        needsPass = true
        guard worker == nil else { return }
        worker = Task {
            while needsPass {
                needsPass = false
                await pass()
            }
            worker = nil
            holdBackgroundActivity()
        }
        holdBackgroundActivity()
    }

    /// Holds a background task while a pass runs or a retry waits, and ends it at once after.
    private func holdBackgroundActivity() {
        guard let background else { return }
        let busy = worker != nil || retry != nil
        if busy, activity == nil {
            activity = background.begin { [weak self] in self?.endBackgroundActivity() }
        } else if !busy {
            endBackgroundActivity()
        }
    }

    private func endBackgroundActivity() {
        guard let id = activity else { return }
        activity = nil
        background?.end(id)
    }

    /// History's sessions, read off the main actor (it lists the recordings folder).
    private nonisolated static func read(_ membership: @Sendable () -> Set<UUID>) async -> Set<UUID> {
        membership()
    }

    /// Waits until no pass is running or waiting to retry.
    func settled() async {
        while let task = worker ?? retry { await task.value }
    }

    private func pass() async {
        do {
            var listed = try await loadListed()
            // Read once per pass. A delete after this read starts another pass, and anything
            // this pass indexes is listed first, so that pass removes it.
            let inHistory = await Self.read(membership)
            let stale = listed.subtracting(inHistory).sorted { $0.uuidString < $1.uuidString }
            if !stale.isEmpty {
                try await index.remove(stale)
                listed.subtract(stale)
                for id in stale { indexed[id] = nil }
                self.listed = listed
                try manifest.save(listed)
            }
            let fresh = analyzed.values.filter { inHistory.contains($0.id) && indexed[$0.id] != $0 }
                .sorted { $0.startedAt > $1.startedAt }
            if !fresh.isEmpty {
                // Listed before Spotlight can hold them, so no stop leaves one unlisted.
                listed.formUnion(fresh.map(\.id))
                try manifest.save(listed)
                self.listed = listed
                try await index.index(fresh.map(SessionEntity.init))
                for session in fresh { indexed[session.id] = session }
            }
            failures = 0
        } catch {
            print("SessionSpotlight: could not update the index; will try again: \(error)")
            scheduleRetry()
        }
    }

    struct ListUnavailable: Error {}

    /// The manifest's IDs. When they are unknown, Spotlight is cleared of this app's sessions
    /// first, so nothing it holds goes unlisted. When the list is only unreadable for now, the
    /// pass fails and is tried again later.
    private func loadListed() async throws -> Set<UUID> {
        if let listed { return listed }
        if !clearedAwaitingList {
            switch manifest.load() {
            case .ids(let ids):
                listed = ids
                return ids
            case .unavailable:
                throw ListUnavailable()
            case .unknown:
                try await index.removeAll()
                indexed = [:]
                clearedAwaitingList = true
            }
        }
        try manifest.save([])
        clearedAwaitingList = false
        listed = []
        return []
    }

    private func scheduleRetry() {
        failures += 1
        guard retry == nil else { return }
        let delay = retryDelay(failures)
        retry = Task {
            try? await Task.sleep(for: delay)
            retry = nil
            requestPass()
            holdBackgroundActivity()
        }
        holdBackgroundActivity()
    }
}

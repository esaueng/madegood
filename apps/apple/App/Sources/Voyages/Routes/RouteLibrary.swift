#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import WaterKit

    /// The iPhone's route library (docs/formats.md, "Route library (iPhone)"): WaterKit's
    /// `RouteStore` in an app-owned `Routes` directory in Application Support, beside the
    /// voyage library and, like it, excluded from backup. Shared with device sync through
    /// `RouteRepository`, which records every edit in the sync ledger; this is the screens'
    /// copy, read again when sync applies changes. Not for navigation.
    @MainActor @Observable
    final class RouteLibrary {
        static let shared = RouteLibrary(repository: .app)

        @ObservationIgnored private let repository: RouteRepository
        private var store: RouteStore?
        private(set) var lastError: String?
        @ObservationIgnored private var observer: (any NSObjectProtocol)?

        init(repository: RouteRepository) {
            self.repository = repository
        }

        var routes: [Route] { store?.routes ?? [] }
        var isAvailable: Bool { store != nil }

        func open() {
            guard store == nil else { return }
            do {
                store = try repository.current()
                lastError = nil
                observer = NotificationCenter.default.addObserver(
                    forName: SyncModel.didApplyChanges, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reload() }
                }
                #if DEBUG
                    seedDemoRouteIfRequested()
                #endif
            } catch {
                lastError = "Couldn’t open the route library. \(error.localizedDescription)"
            }
        }

        /// Reads the library again: device sync changed it.
        func reload() {
            guard store != nil, let current = try? repository.current() else { return }
            if current.routes != store?.routes || current.waypoints != store?.waypoints { store = current }
        }

        func route(_ id: UUID) -> Route? { store?.route(id) }

        func waypoints(of id: UUID) -> [Waypoint] { store?.waypoints(of: id) ?? [] }

        func createRoute() -> Route? {
            perform { try $0.createRoute(named: "", at: .now) }
        }

        func rename(_ id: UUID, to name: String) {
            perform { try $0.renameRoute(id, to: name, at: .now) }
        }

        func delete(_ id: UUID) {
            perform { try $0.deleteRoute(id) }
        }

        func reverse(_ id: UUID) {
            perform { try $0.reverseRoute(id, at: .now) }
        }

        @discardableResult
        func addWaypoint(to id: UUID, latitude: Double, longitude: Double, at index: Int? = nil) -> Waypoint? {
            perform { try $0.addWaypoint(to: id, latitude: latitude, longitude: longitude, at: index, date: .now) }
        }

        func insertWaypoint(inLeg legIndex: Int, of id: UUID) {
            perform { try $0.insertWaypoint(inLeg: legIndex, of: id, date: .now) }
        }

        func moveWaypoint(_ waypointID: UUID, in id: UUID, latitude: Double, longitude: Double) {
            perform {
                try $0.moveWaypoint(waypointID, in: id, latitude: latitude, longitude: longitude, date: .now)
            }
        }

        func removeWaypoint(at index: Int, from id: UUID) {
            perform { try $0.removeWaypoint(at: index, from: id, date: .now) }
        }

        /// Imports the routes in the GPX file at `url` (from the file picker). Returns the new
        /// routes; on failure, nothing is added and `lastError` says why.
        func importGPX(from url: URL) -> [Route] {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= GPXRouteReader.maximumBytes else { throw GPXRouteReader.Failure.tooLarge }
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                let gpx = try GPXRouteReader.read(data)
                return perform {
                    try $0.importGPX(gpx, fallbackName: url.deletingPathExtension().lastPathComponent, at: .now)
                } ?? []
            } catch let failure as GPXRouteReader.Failure {
                lastError = Self.message(for: failure)
            } catch {
                lastError = "Couldn’t read that file."
            }
            return []
        }

        /// A GPX file of route `id` to share, in the exports folder.
        func exportFile(for id: UUID) -> URL? {
            guard let store, let route = store.route(id) else { return nil }
            do {
                let url = try ExportFiles.url(named: "\(Self.fileName(for: route.name)).gpx")
                try store.gpx(for: id).write(to: url, options: .atomic)
                lastError = nil
                return url
            } catch {
                lastError = "Couldn’t export this route."
                return nil
            }
        }

        /// A file name from a route name: letters, digits, spaces and dashes only.
        nonisolated static func fileName(for name: String) -> String {
            let allowed = name.unicodeScalars.map {
                CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" ? Character($0) : "-"
            }
            let text = String(allowed).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? "Route" : String(text.prefix(60))
        }

        nonisolated static func message(for failure: GPXRouteReader.Failure) -> String {
            switch failure {
            case .tooLarge: "That file is too large to import."
            case .encoding: "That file isn’t a UTF-8 GPX file."
            case .documentType, .notGPX: "That file isn’t a GPX file MadeGood can read."
            case .tooManyPoints: "That file has more than \(GPXRouteReader.maximumPoints) points."
            case .invalidPosition: "That file has a point without a valid position, so nothing was imported."
            case .empty: "That file has no routes or waypoints."
            }
        }

        /// Runs an edit through the repository (which records it for sync) and takes the
        /// library as it left it.
        @discardableResult
        private func perform<Result>(_ operation: (inout RouteStore) throws -> Result) -> Result? {
            guard store != nil else { return nil }
            defer { if let current = try? repository.current() { store = current } }
            do {
                let result = try repository.edit(operation)
                lastError = nil
                return result
            } catch {
                lastError = error.localizedDescription
                return nil
            }
        }

        #if DEBUG
            /// UI tests and screenshots (`-demoRoute`): a synthetic three-waypoint route in open
            /// water, added once to an empty library.
            static let demoRouteName = "Demo route"

            private func seedDemoRouteIfRequested() {
                guard ProcessInfo.processInfo.arguments.contains("-demoRoute") else { return }
                seedRoute(named: Self.demoRouteName, at: [(10.0, -30.0), (10.0, -29.95), (10.04, -29.92)])
            }

            /// A synthetic route named `name` through `points`, added once: the existing one
            /// when the library has it.
            @discardableResult
            func seedRoute(named name: String, at points: [(Double, Double)]) -> Route? {
                guard let store else { return nil }
                if let existing = store.routes.first(where: { $0.name == name }) { return existing }
                guard let route = perform({ try $0.createRoute(named: name, at: .now) }) else { return nil }
                for (latitude, longitude) in points {
                    addWaypoint(to: route.id, latitude: latitude, longitude: longitude)
                }
                return self.route(route.id)
            }
        #endif
    }
#endif

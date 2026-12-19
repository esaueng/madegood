#if MADEGOOD_VOYAGES
    import Foundation
    import Observation
    import UIKit

    /// The iPhone's charts for the screens (docs/voyage-navigation.md, "Charts"): the
    /// `ChartStore`, NOAA's region list, one download at a time, the update check and the
    /// chart settings. The app downloads whole regions ahead of time and never fetches chart
    /// tiles while sailing. Not for navigation.
    @MainActor @Observable
    final class ChartLibrary {
        static let shared = ChartLibrary.app()

        enum CatalogState: Equatable {
            case idle
            case loading
            case loaded
            case failed(String)
        }

        struct Download: Equatable {
            var regionID: String
            var fraction: Double
        }

        @ObservationIgnored private let root: URL
        @ObservationIgnored private let network: any ChartNetwork
        @ObservationIgnored private let defaults: UserDefaults
        private var store: ChartStore?
        @ObservationIgnored private var openFiles: [String: MBTilesFile] = [:]
        @ObservationIgnored private var downloadTask: Task<Void, Never>?

        private(set) var charts: [InstalledChart] = []
        private(set) var lastError: String?
        private(set) var regions: [ChartRegion] = []
        private(set) var catalogState = CatalogState.idle
        private(set) var updatesAvailable: Set<String> = []
        private(set) var download: Download?
        /// Changes whenever the set of chart files changes, so chart views rebuild their overlay.
        private(set) var revision = 0

        /// Look for newer NOAA files when the Charts screen opens: one request for every
        /// region, on Wi-Fi only, at most once a day.
        var checksForUpdates: Bool {
            didSet { defaults.set(checksForUpdates, forKey: Self.checksKey) }
        }

        /// Charts only: MapKit draws no map of its own under them and loads none.
        var hidesAppleMap: Bool {
            didSet { defaults.set(hidesAppleMap, forKey: Self.hidesKey) }
        }

        static let checksKey = "charts.checksForUpdates"
        static let hidesKey = "charts.hidesAppleMap"
        static let lastCheckKey = "charts.lastUpdateCheck"
        static let checkInterval: TimeInterval = 24 * 3600

        init(root: URL, network: any ChartNetwork, defaults: UserDefaults = .standard) {
            self.root = root
            self.network = network
            self.defaults = defaults
            checksForUpdates = defaults.object(forKey: Self.checksKey) as? Bool ?? true
            hidesAppleMap = defaults.bool(forKey: Self.hidesKey)
        }

        /// The app's charts, in Application Support (a UI test's own folder in Debug, with
        /// the demo's synthetic charts when launched with `-demoCharts`).
        private static func app() -> ChartLibrary {
            var root = URL.applicationSupportDirectory.appending(path: "Charts", directoryHint: .isDirectory)
            var network: any ChartNetwork = NOAAChartNetwork()
            #if DEBUG
                if let testRoot = VoyageRecorder.testLibraryRoot() {
                    root = testRoot.appending(path: "Charts", directoryHint: .isDirectory)
                }
                if ProcessInfo.processInfo.arguments.contains(ChartDemo.launchArgument) {
                    network = ChartDemo.Network()
                }
            #endif
            return ChartLibrary(root: root, network: network)
        }

        var isAvailable: Bool { store != nil }
        var hasCharts: Bool { !charts.isEmpty }

        func open() {
            guard store == nil else { return }
            do {
                store = try ChartStore(root: root)
                lastError = nil
                reloadCharts()
                #if DEBUG
                    ChartDemo.installIfRequested(into: self)
                #endif
            } catch {
                lastError = "Couldn’t open the charts on this iPhone. \(error.localizedDescription)"
            }
        }

        /// The chart files, most detailed first, opened once each.
        func tileFiles() -> [MBTilesFile] {
            guard let store else { return [] }
            return charts.compactMap { chart in
                if let file = openFiles[chart.id] { return file }
                guard let file = try? MBTilesFile(url: store.url(of: chart)) else { return nil }
                openFiles[chart.id] = file
                return file
            }
            .sorted { $0.metadata.maxZoom > $1.metadata.maxZoom }
        }

        /// The charts with any part in `bounds`, for the source and date labels.
        func charts(in bounds: ChartBounds) -> [InstalledChart] {
            charts.filter { $0.bounds.map { $0.intersects(bounds) } ?? true }
        }

        // MARK: NOAA's regions

        /// Reads NOAA's list of regions (the person opened the region picker: any network).
        func loadRegions() async {
            await fetchCatalog(wifiOnly: false)
        }

        /// Looks for newer NOAA files once a day while the Charts screen is open, if the
        /// setting is on and there are NOAA charts: Wi-Fi only, failing quietly. A request
        /// that reached the network counts, answered or not; one that couldn't leave the
        /// iPhone (no Wi-Fi) doesn't.
        func checkForUpdatesIfDue(now: Date = .now) async {
            guard checksForUpdates, charts.contains(where: { $0.source == .noaa }) else { return }
            let last = defaults.object(forKey: Self.lastCheckKey) as? Date
            if let last, now.timeIntervalSince(last) < Self.checkInterval, last <= now { return }
            if await fetchCatalog(wifiOnly: true) { defaults.set(now, forKey: Self.lastCheckKey) }
        }

        /// Whether a request left the iPhone.
        @discardableResult
        private func fetchCatalog(wifiOnly: Bool) async -> Bool {
            guard catalogState != .loading else { return false }
            catalogState = .loading
            do {
                let data = try await network.catalog(wifiOnly: wifiOnly)
                regions = try NOAAChartCatalog.parse(data)
                catalogState = .loaded
                updatesAvailable = ChartAge.updates(for: charts, in: regions)
                return true
            } catch {
                catalogState = .failed("Couldn’t reach NOAA. \(Self.describe(error))")
                return !Self.neverSent(error)
            }
        }

        /// No connection, or none allowed (Wi-Fi only on cellular, Low Data Mode).
        static func neverSent(_ error: any Error) -> Bool {
            guard let error = error as? URLError else { return false }
            return [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive]
                .contains(error.code)
        }

        // MARK: Downloads

        /// Downloads the region straight from NOAA and adds it, replacing an older copy.
        func download(_ region: ChartRegion) {
            guard download == nil, isAvailable else { return }
            download = Download(regionID: region.id, fraction: 0)
            lastError = nil
            let network = network
            let report: @Sendable (Double) -> Void = { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.download?.regionID == region.id else { return }
                    self.download?.fraction = fraction
                }
            }
            downloadTask = Task { [weak self] in
                let background = UIApplication.shared.beginBackgroundTask(withName: "Chart download")
                defer { UIApplication.shared.endBackgroundTask(background) }
                do {
                    let file = try await network.download(region, progress: report)
                    try Task.checkCancellation()
                    self?.install(file, region: region)
                } catch is CancellationError {
                } catch let error as URLError where error.code == .cancelled {
                } catch {
                    self?.lastError = "Couldn’t download \(region.title). \(Self.describe(error))"
                }
                self?.download = nil
                self?.downloadTask = nil
            }
        }

        func cancelDownload() {
            downloadTask?.cancel()
        }

        private func install(_ file: URL, region: ChartRegion) {
            guard let store else { return }
            let chart = InstalledChart(
                id: region.id, title: region.title, source: .noaa, edition: region.edition,
                bytes: ChartStore.size(of: file), bounds: region.bounds, installed: .now)
            do {
                try store.install(file, as: chart)
                updatesAvailable.remove(region.id)
            } catch {
                try? FileManager.default.removeItem(at: file)
                lastError = "\(region.title) from NOAA isn’t a chart this app can show."
            }
            openFiles[region.id] = nil
            reloadCharts()
        }

        // MARK: Import and delete

        func importFile(from url: URL) {
            guard let store else { return }
            do {
                _ = try store.importFile(from: url)
                lastError = nil
            } catch ChartStore.StoreError.notAChart(.unsupportedFormat(let format)) {
                lastError =
                    "That file’s tiles are \(format), which this app can’t show. Use raster MBTiles (PNG or JPEG)."
            } catch {
                lastError = "That file isn’t an MBTiles chart this app can read."
            }
            reloadCharts()
        }

        func delete(_ id: String) {
            guard let store else { return }
            do {
                try store.delete(id)
            } catch {
                lastError = "Couldn’t delete the chart. \(error.localizedDescription)"
            }
            openFiles[id] = nil
            updatesAvailable.remove(id)
            reloadCharts()
        }

        private func reloadCharts() {
            charts = store?.charts ?? []
            openFiles = openFiles.filter { id, _ in charts.contains { $0.id == id } }
            revision += 1
        }

        private static func describe(_ error: any Error) -> String {
            if let error = error as? URLError {
                switch error.code {
                case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                    return "No connection."
                case .timedOut, .cannotConnectToHost, .cannotFindHost:
                    return "NOAA didn’t answer."
                default:
                    return error.localizedDescription
                }
            }
            if case ChartNetworkError.http(let status) = error { return "NOAA answered \(status)." }
            if error is NOAAChartCatalog.CatalogError { return "NOAA’s answer couldn’t be read." }
            return error.localizedDescription
        }
    }
#endif

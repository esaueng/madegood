#if DEBUG && MADEGOOD_VOYAGES  // uses Debug-only demo fixtures
    import MapKit
    import SQLite3
    import UIKit
    import XCTest

    @testable import MadeGood

    /// Offline charts (#380): the MBTiles reader, tile overlay, NOAA's region list, the chart
    /// store and the update check. Synthetic charts at 10°N 30°W only.
    @MainActor
    final class ChartTests: XCTestCase {
        private var directory: URL!

        override func setUpWithError() throws {
            directory = FileManager.default.temporaryDirectory.appending(
                path: "ChartTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        override func tearDownWithError() throws {
            try? FileManager.default.removeItem(at: directory)
        }

        private let bounds = ChartBounds(west: -30.2, south: 9.8, east: -29.8, north: 10.2)

        private func chartFile(_ name: String = "chart", zooms: ClosedRange<Int> = 8...10, format: String = "png")
            throws -> URL
        {
            let url = directory.appending(path: "\(name).mbtiles", directoryHint: .notDirectory)
            try MBTilesWriter.write(to: url, name: "Test \(name)", bounds: bounds, zooms: zooms, format: format)
            return url
        }

        // MARK: Reader

        func testReadsMetadataAndTilesWithRowsFromTheNorth() throws {
            let file = try MBTilesFile(url: try chartFile())
            XCTAssertEqual(file.metadata.name, "Test chart")
            XCTAssertEqual(file.metadata.format, "png")
            XCTAssertEqual(file.metadata.minZoom, 8)
            XCTAssertEqual(file.metadata.maxZoom, 10)
            XCTAssertEqual(file.metadata.bounds, bounds)
            // The writer stores rows from the south; the reader answers in MapKit's rows from the north.
            let tile = ChartTileOverlay.tile(z: 10, latitude: 10, longitude: -30)
            let data = try XCTUnwrap(file.tile(z: 10, x: tile.x, y: tile.y))
            let image = try XCTUnwrap(UIImage(data: data))
            XCTAssertEqual(image.size, CGSize(width: 256, height: 256))
            XCTAssertNil(file.tile(z: 10, x: tile.x, y: (1 << 10) - 1 - tile.y), "a row counted from the south")
            XCTAssertNil(file.tile(z: 10, x: 0, y: 0), "outside the chart")
            XCTAssertNil(file.tile(z: 31, x: 0, y: 0))
        }

        func testRejectsFilesThatAreNotRasterMBTiles() throws {
            let text = directory.appending(path: "text.mbtiles")
            try Data("not a database".utf8).write(to: text)
            XCTAssertThrowsError(try MBTilesFile(url: text)) { error in
                XCTAssertEqual(error as? MBTilesFile.OpenError, .unreadable)
            }
            let vector = try chartFile("vector", format: "pbf")
            XCTAssertThrowsError(try MBTilesFile(url: vector)) { error in
                XCTAssertEqual(error as? MBTilesFile.OpenError, .unsupportedFormat("pbf"))
            }
        }

        func testATileLargerThanTheLimitIsMissing() throws {
            let url = directory.appending(path: "big.mbtiles")
            let big = Data(count: MBTilesFile.maxTileBytes + 1)
            try MBTilesWriter.write(to: url, name: "Big", bounds: bounds, zooms: 8...8) { _, _, _ in big }
            let file = try MBTilesFile(url: url)
            let tile = ChartTileOverlay.tile(z: 8, latitude: 10, longitude: -30)
            XCTAssertNil(file.tile(z: 8, x: tile.x, y: tile.y))
        }

        func testBoundsAcrossTheAntimeridian() throws {
            let across = try XCTUnwrap(ChartBounds(mbtiles: "170,-10,-170,10"))
            XCTAssertTrue(across.contains(latitude: 0, longitude: 179))
            XCTAssertTrue(across.contains(latitude: 0, longitude: -175))
            XCTAssertFalse(across.contains(latitude: 0, longitude: 0))
            XCTAssertTrue(across.intersects(ChartBounds(west: -172, south: 0, east: -160, north: 5)))
            XCTAssertFalse(across.intersects(ChartBounds(west: -160, south: 0, east: -150, north: 5)))
            XCTAssertNil(ChartBounds(mbtiles: "0,10,5,5"), "south above north")
            XCTAssertNil(ChartBounds(mbtiles: "a,b,c,d"))
        }

        // MARK: Overlay

        func testTheOverlayEnlargesTheDeepestTilePastAChartsLastZoom() throws {
            let file = try MBTilesFile(url: try chartFile(zooms: 8...10))
            let deep = ChartTileOverlay.tile(z: 12, latitude: 10, longitude: -30)
            let data = try XCTUnwrap(ChartTileOverlay.tile(z: 12, x: deep.x, y: deep.y, from: [file]))
            XCTAssertEqual(UIImage(data: data)?.size, CGSize(width: 256, height: 256))
            let tooDeep = ChartTileOverlay.tile(z: 10 + ChartTileOverlay.maxOverzoom + 1, latitude: 10, longitude: -30)
            XCTAssertNil(
                ChartTileOverlay.tile(
                    z: 10 + ChartTileOverlay.maxOverzoom + 1, x: tooDeep.x, y: tooDeep.y, from: [file]))
            XCTAssertNil(ChartTileOverlay.tile(z: 9, x: 0, y: 0, from: [file]), "no chart there")
        }

        func testTileAddressesMatchWebMercator() {
            let tile = ChartTileOverlay.tile(z: 1, latitude: 10, longitude: -30)
            XCTAssertEqual(tile.x, 0)
            XCTAssertEqual(tile.y, 0)
            let area = ChartTileOverlay.bounds(z: 1, x: 0, y: 0)
            XCTAssertEqual(area.west, -180)
            XCTAssertEqual(area.east, 0)
            XCTAssertEqual(area.south, 0, accuracy: 1e-9)
            XCTAssertEqual(area.north, 85.0511, accuracy: 1e-4)
        }

        // MARK: NOAA's regions

        private func catalogJSON(_ features: String) -> Data {
            Data(#"{"displayFieldName":"name","features":[\#(features)]}"#.utf8)
        }

        func testParsesNOAAsRegionListAndIgnoresItsURLs() throws {
            let data = catalogJSON(
                #"""
                {"attributes":{"name":"ncds_99b","date_creat":"05 28 2024, 17:35","size":230.17,"baseline":"https://example.invalid/x.mbtiles"},
                 "geometry":{"rings":[[[-30.2,9.8],[-30.2,10.2],[-29.8,10.2],[-29.8,9.8],[-30.2,9.8]]]}},
                {"attributes":{"name":"ncds_99a","date_creat":"06 01 2024, 08:00","size":35},
                 "geometry":{"rings":[[[-31,9],[-31,10],[-30,10],[-30,9]]]}}
                """#)
            let regions = try NOAAChartCatalog.parse(data)
            XCTAssertEqual(regions.map(\.id), ["ncds_99a", "ncds_99b"])
            let region = regions[1]
            XCTAssertEqual(region.title, "Region 99b")
            XCTAssertEqual(region.edition, Date(timeIntervalSince1970: 1_716_917_700))
            XCTAssertEqual(region.megabytes, 230.17)
            XCTAssertEqual(region.bounds, ChartBounds(west: -30.2, south: 9.8, east: -29.8, north: 10.2))
            XCTAssertEqual(
                region.downloadURL.absoluteString, "https://distribution.charts.noaa.gov/ncds/mbtiles/ncds_99b.mbtiles")
        }

        func testLeavesOutRegionsThatDontLookLikeNOAAs() throws {
            let ring = #""geometry":{"rings":[[[-31,9],[-31,10],[-30,10],[-30,9]]]}"#
            let data = catalogJSON(
                [
                    #"{"attributes":{"name":"../evil","date_creat":"05 28 2024, 17:35","size":1},\#(ring)}"#,
                    #"{"attributes":{"name":"ncds_98","date_creat":"yesterday","size":1},\#(ring)}"#,
                    #"{"attributes":{"name":"ncds_97","date_creat":"05 28 2024, 17:35","size":-1},\#(ring)}"#,
                    #"{"attributes":{"name":"ncds_96","date_creat":"05 28 2024, 17:35","size":1}}"#,
                    #"{"attributes":{"name":"ncds_95","date_creat":"05 28 2024, 17:35","size":1},\#(ring)}"#,
                    #"{"attributes":{"name":"ncds_95","date_creat":"05 29 2024, 17:35","size":1},\#(ring)}"#,
                ].joined(separator: ","))
            let regions = try NOAAChartCatalog.parse(data)
            XCTAssertEqual(regions.map(\.id), ["ncds_95"])
            XCTAssertThrowsError(try NOAAChartCatalog.parse(Data("<html>".utf8)))
        }

        func testTheCatalogRequestAsksForEveryRegion() throws {
            let components = try XCTUnwrap(URLComponents(url: NOAAChartCatalog.url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.scheme, "https")
            XCTAssertEqual(components.host, "gis.charttools.noaa.gov")
            XCTAssertEqual(components.queryItems?.first { $0.name == "where" }?.value, "1=1")
        }

        // MARK: Store

        func testInstallsChartsIntoABackupExcludedFolderAndRemembersThem() throws {
            let root = directory.appending(path: "Charts", directoryHint: .isDirectory)
            let store = try ChartStore(root: root)
            XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            let chart = InstalledChart(
                id: "ncds_99a", title: "Region 99a", source: .noaa, edition: ChartDemo.edition, bytes: 10,
                bounds: nil, installed: .now)
            try store.install(try chartFile(), as: chart)
            XCTAssertEqual(store.charts.map(\.id), ["ncds_99a"])
            XCTAssertEqual(store.charts.first?.bounds, bounds, "from the file when the region has none")

            // A crash mid-download leaves a partial file: the next open removes it.
            try Data("partial".utf8).write(to: root.appending(path: "x.partial"))
            let reopened = try ChartStore(root: root)
            XCTAssertEqual(reopened.charts.map(\.id), ["ncds_99a"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "x.partial").path))

            try reopened.delete("ncds_99a")
            XCTAssertTrue(reopened.charts.isEmpty)
            XCTAssertTrue(try ChartStore(root: root).charts.isEmpty)
        }

        func testAFileThatIsNotAChartIsNotInstalled() throws {
            let root = directory.appending(path: "Charts", directoryHint: .isDirectory)
            let store = try ChartStore(root: root)
            let junk = directory.appending(path: "junk.mbtiles")
            try Data("junk".utf8).write(to: junk)
            let chart = InstalledChart(
                id: "ncds_99a", title: "Region 99a", source: .noaa, edition: nil, bytes: 4, bounds: nil,
                installed: .now)
            XCTAssertThrowsError(try store.install(junk, as: chart))
            XCTAssertTrue(store.charts.isEmpty)
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0 != "charts.json" }, [])
        }

        func testImportsAFileUnderItsOwnName() throws {
            let store = try ChartStore(root: directory.appending(path: "Charts", directoryHint: .isDirectory))
            let source = try chartFile("harbour")
            let chart = try store.importFile(from: source)
            XCTAssertEqual(chart.source, .imported)
            XCTAssertEqual(chart.title, "Test harbour")
            XCTAssertNil(chart.edition)
            XCTAssertGreaterThan(chart.bytes, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the person's file stays")
        }

        // MARK: Age and updates

        func testOldChartsAreOutOfDateAndNewerNOAAFilesAreUpdates() {
            let now = Date(timeIntervalSince1970: 1_797_000_000)  // December 2026
            XCTAssertTrue(ChartAge.isOutOfDate(ChartDemo.edition, now: now))
            XCTAssertFalse(ChartAge.isOutOfDate(now.addingTimeInterval(-30 * 86400), now: now))
            XCTAssertFalse(ChartAge.isOutOfDate(nil, now: now))

            let installed = [
                InstalledChart(
                    id: "ncds_99a", title: "", source: .noaa, edition: ChartDemo.edition, bytes: 0, bounds: nil,
                    installed: now),
                InstalledChart(
                    id: "ncds_99b", title: "", source: .noaa, edition: ChartDemo.edition, bytes: 0, bounds: nil,
                    installed: now),
                InstalledChart(
                    id: "imported-1", title: "", source: .imported, edition: nil, bytes: 0, bounds: nil, installed: now),
            ]
            let regions = [
                ChartRegion(id: "ncds_99a", edition: ChartDemo.edition, megabytes: 1, bounds: bounds),
                ChartRegion(
                    id: "ncds_99b", edition: ChartDemo.edition.addingTimeInterval(7 * 86400), megabytes: 1,
                    bounds: bounds),
            ]
            XCTAssertEqual(ChartAge.updates(for: installed, in: regions), ["ncds_99b"])
        }

        func testLabelsNameTheSourceAndCallOldChartsOutOfDate() {
            let now = Date(timeIntervalSince1970: 1_797_000_000)
            let noaa = InstalledChart(
                id: "ncds_99a", title: "", source: .noaa, edition: ChartDemo.edition, bytes: 0, bounds: nil,
                installed: now)
            let imported = InstalledChart(
                id: "imported-1", title: "", source: .imported, edition: nil, bytes: 0, bounds: nil, installed: now)
            let month = ChartDemo.edition.formatted(.dateTime.month(.abbreviated).year())
            XCTAssertEqual(ChartLabels.text(for: [noaa], now: now), "NOAA chart · \(month) · out of date")
            XCTAssertEqual(ChartLabels.text(for: [imported], now: now), "Imported chart")
            XCTAssertEqual(
                ChartLabels.text(for: [noaa, imported], now: now), "NOAA and imported charts · \(month) · out of date")
        }

        func testTheUpdateCheckRunsOnWiFiAtMostDailyAndOnlyWithNOAACharts() async throws {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "ChartTests-\(UUID().uuidString)"))
            let network = CountingNetwork()
            let library = ChartLibrary(
                root: directory.appending(path: "Charts", directoryHint: .isDirectory), network: network,
                defaults: defaults)
            library.open()
            let now = Date(timeIntervalSince1970: 1_797_000_000)
            await library.checkForUpdatesIfDue(now: now)
            XCTAssertEqual(network.catalogRequests, [], "no NOAA charts: nothing to check")

            library.download(ChartDemo.regions[0])
            for _ in 0..<100 where library.download != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(library.charts.map(\.id), ["ncds_99a"])

            await library.checkForUpdatesIfDue(now: now)
            XCTAssertEqual(network.catalogRequests, [true], "Wi-Fi only")
            XCTAssertEqual(library.updatesAvailable, ["ncds_99a"])
            await library.checkForUpdatesIfDue(now: now.addingTimeInterval(3600))
            XCTAssertEqual(network.catalogRequests, [true], "once a day")
            library.checksForUpdates = false
            await library.checkForUpdatesIfDue(now: now.addingTimeInterval(2 * 86400))
            XCTAssertEqual(network.catalogRequests, [true], "off")

            await library.loadRegions()
            XCTAssertEqual(network.catalogRequests, [true, false], "the picker asks on any network")
        }

        // MARK: Review fixes

        func testTilesThatDeclareAHugeImageAreMissing() throws {
            // A small file whose header declares an image far larger than a chart tile.
            let wide = UIGraphicsImageRenderer(
                size: CGSize(width: ChartTileOverlay.maxTilePixels + 1, height: 4),
                format: {
                    let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format
                }()
            ).pngData { _ in }
            let url = directory.appending(path: "wide.mbtiles")
            try MBTilesWriter.write(to: url, name: "Wide", bounds: bounds, zooms: 8...8) { _, _, _ in wide }
            let file = try MBTilesFile(url: url)
            let tile = ChartTileOverlay.tile(z: 8, latitude: 10, longitude: -30)
            XCTAssertNotNil(file.tile(z: 8, x: tile.x, y: tile.y), "the file has the tile")
            XCTAssertNil(ChartTileOverlay.tile(z: 8, x: tile.x, y: tile.y, from: [file]))
            let deep = ChartTileOverlay.tile(z: 10, latitude: 10, longitude: -30)
            XCTAssertNil(ChartTileOverlay.tile(z: 10, x: deep.x, y: deep.y, from: [file]), "never enlarged")
            XCTAssertTrue(ChartTileOverlay.isDrawable(MBTilesWriter.gridTile(z: 8, x: 0, y: 0)))
        }

        func testAFileWhoseDescriptionTakesTooLongIsNotOpened() throws {
            let url = try chartFile("slow")
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            let slow = """
                DROP TABLE metadata;
                CREATE VIEW metadata AS
                    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c)
                    SELECT 'name' AS name, (SELECT count(*) FROM c WHERE x < 0 LIMIT 1) AS value;
                """
            XCTAssertEqual(sqlite3_exec(db, slow, nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)

            let start = Date()
            XCTAssertThrowsError(try MBTilesFile(url: url)) { error in
                XCTAssertEqual(error as? MBTilesFile.OpenError, .tooSlow)
            }
            XCTAssertLessThan(Date().timeIntervalSince(start), MBTilesFile.openTimeLimit + 2)
        }

        func testANewVersionReplacesTheOldFileOnlyAfterTheIndexNamesIt() throws {
            let root = directory.appending(path: "Charts", directoryHint: .isDirectory)
            let store = try ChartStore(root: root)
            var chart = InstalledChart(
                id: "ncds_99a", title: "Region 99a", source: .noaa, edition: ChartDemo.edition, bytes: 1,
                bounds: nil, installed: .now)
            let first = try store.install(try chartFile("first"), as: chart)
            chart.edition = ChartDemo.edition.addingTimeInterval(7 * 86400)
            let second = try store.install(try chartFile("second"), as: chart)
            XCTAssertNotEqual(first.fileName, second.fileName, "a new file for every version")
            let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter {
                $0.hasSuffix(".mbtiles")
            }
            XCTAssertEqual(files, [second.fileName], "the old version is gone")
            let reopened = try ChartStore(root: root)
            XCTAssertEqual(reopened.charts.map(\.edition), [chart.edition])
            XCTAssertEqual(try MBTilesFile(url: reopened.url(of: reopened.charts[0])).metadata.name, "Test second")
        }

        func testADeleteThatCantWriteTheIndexKeepsTheChart() throws {
            let root = directory.appending(path: "Charts", directoryHint: .isDirectory)
            let store = try ChartStore(root: root)
            let chart = InstalledChart(
                id: "ncds_99a", title: "Region 99a", source: .noaa, edition: nil, bytes: 1, bounds: nil,
                installed: .now)
            try store.install(try chartFile(), as: chart)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
            XCTAssertThrowsError(try store.delete("ncds_99a"))
            XCTAssertEqual(store.charts.map(\.id), ["ncds_99a"], "still listed, as on disk")
            let kept = try XCTUnwrap(store.charts.first)
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(of: kept).path))
        }

        func testVisibleBoundsWrapAcrossTheAntimeridian() {
            let view = ChartBounds.visible(latitude: 50, longitude: 179, latitudeSpan: 4, longitudeSpan: 6)
            XCTAssertEqual(view.west, 176, accuracy: 1e-9)
            XCTAssertEqual(view.east, -178, accuracy: 1e-9)
            XCTAssertTrue(view.intersects(ChartBounds(west: -180, south: 44.7, east: -173.4, north: 61.58)))
            XCTAssertTrue(view.intersects(ChartBounds(west: 165.67, south: 47.87, east: 180, north: 68)))
            let world = ChartBounds.visible(latitude: 0, longitude: 0, latitudeSpan: 170, longitudeSpan: 400)
            XCTAssertEqual(world.west, -180)
            XCTAssertEqual(world.east, 180)
        }

        func testAFailedUpdateCheckCountsTowardTheDailyLimitUnlessNothingWasSent() async throws {
            let now = Date(timeIntervalSince1970: 1_797_000_000)
            for (failure, expected) in [
                (ChartNetworkError.http(503) as any Error, [true]),
                (URLError(.notConnectedToInternet) as any Error, [true, true]),
            ] {
                let defaults = try XCTUnwrap(UserDefaults(suiteName: "ChartTests-\(UUID().uuidString)"))
                let network = CountingNetwork()
                let library = ChartLibrary(
                    root: directory.appending(path: "Charts-\(UUID().uuidString)", directoryHint: .isDirectory),
                    network: network, defaults: defaults)
                library.open()
                library.download(ChartDemo.regions[0])
                for _ in 0..<100 where library.download != nil { try await Task.sleep(for: .milliseconds(20)) }
                network.failure = failure
                await library.checkForUpdatesIfDue(now: now)
                await library.checkForUpdatesIfDue(now: now.addingTimeInterval(60))
                XCTAssertEqual(network.catalogRequests, expected, "\(failure)")
            }
        }

        /// Moving the camera while SwiftUI updates the chart reports the new bounds only
        /// afterwards: the screens store them in `@State`, and MapKit calls the delegate from
        /// inside `setCamera`, so reporting at once modified state during a view update (#415).
        func testBoundsAreReportedAfterTheViewUpdate() async {
            let library = ChartLibrary(root: directory.appending(path: "bounds"), network: CountingNetwork())
            let map = MKMapView(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
            let coordinator = VoyageChartView.Coordinator()
            map.delegate = coordinator
            // A chart in a window, laid out, as when the first position comes late.
            let window = UIWindow(frame: map.frame)
            window.addSubview(map)
            window.isHidden = false
            VoyageChartView(library: library).update(map, coordinator: coordinator)
            map.layoutIfNeeded()

            let reported = expectation(description: "bounds reported")
            reported.assertForOverFulfill = false
            var updating = false
            var duringUpdate = 0
            var last: ChartBounds?
            var chart = VoyageChartView(library: library)
            chart.follow = .init(latitude: 10, longitude: -30, heading: 0)
            chart.onVisibleBoundsChange = { bounds in
                if updating { duringUpdate += 1 }
                last = bounds
                if bounds.south < 10, bounds.north > 10 { reported.fulfill() }
            }
            updating = true
            chart.update(map, coordinator: coordinator)
            updating = false
            XCTAssertEqual(duringUpdate, 0, "bounds reported during the view update")
            await fulfillment(of: [reported], timeout: 5)
            XCTAssertTrue(last.map { $0.west < -30 && $0.east > -30 } == true, "bounds: \(String(describing: last))")
        }

        /// The demo's synthetic charts, with NOAA listing a newer 99a.
        private final class CountingNetwork: ChartNetwork, @unchecked Sendable {
            private let lock = NSLock()
            private var requests: [Bool] = []
            var catalogRequests: [Bool] { lock.withLock { requests } }
            /// Every catalog request fails with this, when set.
            var failure: (any Error)?

            func catalog(wifiOnly: Bool) async throws -> Data {
                lock.withLock { requests.append(wifiOnly) }
                if let failure { throw failure }
                var regions = ChartDemo.regions
                regions[0].edition = ChartDemo.edition.addingTimeInterval(86400)
                return ChartDemo.catalogJSON(regions)
            }

            func download(_ region: ChartRegion, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
                let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mbtiles")
                try MBTilesWriter.write(to: url, name: region.title, bounds: region.bounds, zooms: 8...9)
                return url
            }
        }
    }
#endif

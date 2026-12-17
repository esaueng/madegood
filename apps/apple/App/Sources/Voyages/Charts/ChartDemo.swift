#if DEBUG && MADEGOOD_VOYAGES
    import Foundation
    import SQLite3
    import UIKit

    /// UI tests and screenshots (`-demoCharts`, Debug builds): two synthetic "regions" in
    /// open water at 10°N 30°W, around the demo route, with no network. Their tiles are a
    /// labelled grid, nothing like a real chart. `-demoChartInstalled` installs the first at
    /// launch. Both carry NOAA's frozen edition date (28 May 2024), so they show as out of
    /// date.
    @MainActor
    enum ChartDemo {
        static let launchArgument = "-demoCharts"
        static let installedArgument = "-demoChartInstalled"
        nonisolated static let edition = Date(timeIntervalSince1970: 1_716_917_700)  // 2024-05-28 17:35 UTC

        nonisolated static let regions: [ChartRegion] = [
            ChartRegion(
                id: "ncds_99a", edition: edition, megabytes: 0.4,
                bounds: ChartBounds(west: -30.2, south: 9.8, east: -29.8, north: 10.2)),
            ChartRegion(
                id: "ncds_99b", edition: edition, megabytes: 0.4,
                bounds: ChartBounds(west: -29.8, south: 9.8, east: -29.4, north: 10.2)),
        ]

        static func installIfRequested(into library: ChartLibrary) {
            guard ProcessInfo.processInfo.arguments.contains(launchArgument),
                ProcessInfo.processInfo.arguments.contains(installedArgument),
                !library.charts.contains(where: { $0.id == regions[0].id })
            else { return }
            library.download(regions[0])
        }

        struct Network: ChartNetwork {
            func catalog(wifiOnly: Bool) async throws -> Data {
                try await Task.sleep(for: .milliseconds(300))
                return catalogJSON(regions)
            }

            func download(_ region: ChartRegion, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
                for step in 1...4 {
                    try await Task.sleep(for: .milliseconds(150))
                    progress(Double(step) / 5)
                }
                let url = FileManager.default.temporaryDirectory.appending(
                    path: "\(UUID().uuidString).mbtiles", directoryHint: .notDirectory)
                try MBTilesWriter.write(
                    to: url, name: "Demo \(region.title)", bounds: region.bounds, zooms: 8...13)
                progress(1)
                return url
            }
        }

        /// NOAA's catalog answer, in its shape, for `regions`.
        nonisolated static func catalogJSON(_ regions: [ChartRegion]) -> Data {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "MM dd yyyy, HH:mm"
            let features: [[String: Any]] = regions.map { region in
                let b = region.bounds
                return [
                    "attributes": [
                        "name": region.id, "date_creat": formatter.string(from: region.edition),
                        "size": region.megabytes,
                    ],
                    "geometry": [
                        "rings": [[[b.west, b.south], [b.west, b.north], [b.east, b.north], [b.east, b.south]]]
                    ],
                ]
            }
            return (try? JSONSerialization.data(withJSONObject: ["features": features])) ?? Data()
        }
    }

    /// Writes small synthetic MBTiles files: a labelled grid on pale blue, for the demo and
    /// tests. Rows are stored from the south, as MBTiles does.
    enum MBTilesWriter {
        struct WriteError: Error {}

        static func write(
            to url: URL, name: String, bounds: ChartBounds, zooms: ClosedRange<Int>, format: String = "png",
            tile: ((Int, Int, Int) -> Data)? = nil
        ) throws {
            var db: OpaquePointer?
            guard sqlite3_open(url.path(percentEncoded: false), &db) == SQLITE_OK, let db else {
                sqlite3_close(db)
                throw WriteError()
            }
            defer { sqlite3_close(db) }
            let schema = """
                CREATE TABLE metadata (name TEXT, value TEXT);
                CREATE TABLE tiles (zoom_level INTEGER, tile_column INTEGER, tile_row INTEGER, tile_data BLOB);
                CREATE UNIQUE INDEX tile_index ON tiles (zoom_level, tile_column, tile_row);
                BEGIN;
                """
            guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw WriteError() }
            let metadata = [
                ("name", name), ("format", format),
                ("bounds", "\(bounds.west),\(bounds.south),\(bounds.east),\(bounds.north)"),
                ("minzoom", "\(zooms.lowerBound)"), ("maxzoom", "\(zooms.upperBound)"), ("type", "baselayer"),
            ]
            for (key, value) in metadata {
                try insert(db, "INSERT INTO metadata VALUES (?, ?)") { query in
                    sqlite3_bind_text(query, 1, key, -1, transient)
                    sqlite3_bind_text(query, 2, value, -1, transient)
                }
            }
            for z in zooms {
                let northWest = ChartTileOverlay.tile(z: z, latitude: bounds.north, longitude: bounds.west)
                let southEast = ChartTileOverlay.tile(z: z, latitude: bounds.south, longitude: bounds.east)
                for x in northWest.x...southEast.x {
                    for y in northWest.y...southEast.y {
                        let data = tile?(z, x, y) ?? gridTile(z: z, x: x, y: y)
                        try insert(db, "INSERT INTO tiles VALUES (?, ?, ?, ?)") { query in
                            sqlite3_bind_int(query, 1, Int32(z))
                            sqlite3_bind_int(query, 2, Int32(x))
                            sqlite3_bind_int(query, 3, Int32((1 << z) - 1 - y))
                            _ = data.withUnsafeBytes { bytes in
                                sqlite3_bind_blob(query, 4, bytes.baseAddress, Int32(bytes.count), transient)
                            }
                        }
                    }
                }
            }
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else { throw WriteError() }
        }

        /// 256 px: pale blue with a grid and the tile's address.
        static func gridTile(z: Int, x: Int, y: Int) -> Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format)
            return renderer.pngData { context in
                UIColor(red: 0.78, green: 0.88, blue: 0.95, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
                UIColor(red: 0.3, green: 0.45, blue: 0.6, alpha: 1).setFill()
                for offset in stride(from: 0, through: 256, by: 64) {
                    context.fill(CGRect(x: CGFloat(offset) - 1, y: 0, width: 2, height: 256))
                    context.fill(CGRect(x: 0, y: CGFloat(offset) - 1, width: 256, height: 2))
                }
                let label = "DEMO \(z)/\(x)/\(y)" as NSString
                label.draw(
                    at: CGPoint(x: 8, y: 8),
                    withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold)])
            }
        }

        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        private static func insert(_ db: OpaquePointer, _ sql: String, bind: (OpaquePointer) -> Void) throws {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else { throw WriteError() }
            defer { sqlite3_finalize(query) }
            bind(query)
            guard sqlite3_step(query) == SQLITE_DONE else { throw WriteError() }
        }
    }
#endif

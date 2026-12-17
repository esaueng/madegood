#if MADEGOOD_VOYAGES
    import Foundation
    import SQLite3

    /// A chart file in the MBTiles format (a SQLite database of map tiles, MBTiles 1.3), read
    /// with the system SQLite, read-only. Files come from NOAA or from the person (import), so
    /// a file is untrusted: it is opened read-only with the schema untrusted, and a tile larger
    /// than `maxTileBytes` is treated as missing. Safe to use from any thread; reads are
    /// serialized. Not for navigation.
    final class MBTilesFile: @unchecked Sendable {
        enum OpenError: Error, Equatable {
            /// Not a SQLite database, or one SQLite can't open.
            case unreadable
            /// A database without a `tiles` table or view.
            case notMBTiles
            /// Tiles in a format MapKit can't draw (vector tiles, for example).
            case unsupportedFormat(String)
        }

        struct Metadata: Equatable, Sendable {
            var name: String?
            /// `png`, `jpg` or `webp`.
            var format: String
            /// West, south, east, north in degrees, from the file's `bounds`.
            var bounds: ChartBounds?
            var minZoom: Int
            var maxZoom: Int
        }

        /// A tile larger than this is treated as missing: chart tiles are a few kB to tens of kB.
        static let maxTileBytes = 2 << 20
        static let drawableFormats: Set<String> = ["png", "jpg", "jpeg", "webp"]

        let url: URL
        let metadata: Metadata
        private let lock = NSLock()
        private var db: OpaquePointer?
        private var tileQuery: OpaquePointer?

        init(url: URL) throws {
            self.url = url
            var handle: OpaquePointer?
            guard
                sqlite3_open_v2(
                    url.path(percentEncoded: false), &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
                    == SQLITE_OK,
                let handle
            else {
                sqlite3_close(handle)
                throw OpenError.unreadable
            }
            // Untrusted files: no functions or virtual tables from the schema, and no writes.
            sqlite3_exec(handle, "PRAGMA trusted_schema = OFF; PRAGMA query_only = ON;", nil, nil, nil)
            // SQLite opens any file lazily: the first read shows whether it is a database.
            guard sqlite3_exec(handle, "SELECT count(*) FROM sqlite_master", nil, nil, nil) == SQLITE_OK else {
                sqlite3_close(handle)
                throw OpenError.unreadable
            }
            do {
                metadata = try Self.readMetadata(handle)
            } catch {
                sqlite3_close(handle)
                throw error
            }
            var query: OpaquePointer?
            let sql = "SELECT tile_data FROM tiles WHERE zoom_level = ? AND tile_column = ? AND tile_row = ? LIMIT 1"
            guard sqlite3_prepare_v2(handle, sql, -1, &query, nil) == SQLITE_OK else {
                sqlite3_finalize(query)
                sqlite3_close(handle)
                throw OpenError.notMBTiles
            }
            db = handle
            tileQuery = query
        }

        deinit {
            sqlite3_finalize(tileQuery)
            sqlite3_close(db)
        }

        /// The tile at zoom `z`, column `x` and row `y`, with rows counted from the north as
        /// MapKit does (MBTiles counts them from the south), or nil when the file has none.
        func tile(z: Int, x: Int, y: Int) -> Data? {
            guard (0...30).contains(z) else { return nil }
            let row = (1 << z) - 1 - y
            lock.lock()
            defer { lock.unlock() }
            guard let tileQuery else { return nil }
            defer { sqlite3_reset(tileQuery) }
            sqlite3_bind_int(tileQuery, 1, Int32(z))
            sqlite3_bind_int(tileQuery, 2, Int32(x))
            sqlite3_bind_int(tileQuery, 3, Int32(row))
            guard sqlite3_step(tileQuery) == SQLITE_ROW else { return nil }
            let count = Int(sqlite3_column_bytes(tileQuery, 0))
            guard count > 0, count <= Self.maxTileBytes, let bytes = sqlite3_column_blob(tileQuery, 0) else {
                return nil
            }
            return Data(bytes: bytes, count: count)
        }

        // MARK: Metadata

        private static func readMetadata(_ db: OpaquePointer) throws -> Metadata {
            guard
                let tiles = string(
                    db, "SELECT type FROM sqlite_master WHERE name = 'tiles' AND type IN ('table', 'view')"),
                !tiles.isEmpty
            else { throw OpenError.notMBTiles }
            var values: [String: String] = [:]
            var query: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT name, value FROM metadata LIMIT 200", -1, &query, nil) == SQLITE_OK {
                while sqlite3_step(query) == SQLITE_ROW {
                    guard let name = text(query, 0), let value = text(query, 1) else { continue }
                    values[name] = value
                }
            }
            sqlite3_finalize(query)
            // MBTiles 1.0 files without a format hold PNG tiles.
            let format = (values["format"] ?? "png").lowercased()
            guard drawableFormats.contains(format) else { throw OpenError.unsupportedFormat(format) }
            var minZoom = values["minzoom"].flatMap { Int($0) }
            var maxZoom = values["maxzoom"].flatMap { Int($0) }
            if minZoom == nil || maxZoom == nil,
                let range = zoomRange(db)
            {
                minZoom = minZoom ?? range.lowerBound
                maxZoom = maxZoom ?? range.upperBound
            }
            guard let minZoom, let maxZoom, 0 <= minZoom, minZoom <= maxZoom, maxZoom <= 24 else {
                throw OpenError.notMBTiles
            }
            return Metadata(
                name: values["name"].map { String($0.prefix(120)) }, format: format,
                bounds: values["bounds"].flatMap(ChartBounds.init(mbtiles:)), minZoom: minZoom, maxZoom: maxZoom)
        }

        private static func zoomRange(_ db: OpaquePointer) -> ClosedRange<Int>? {
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            guard
                sqlite3_prepare_v2(db, "SELECT MIN(zoom_level), MAX(zoom_level) FROM tiles", -1, &query, nil)
                    == SQLITE_OK, sqlite3_step(query) == SQLITE_ROW,
                sqlite3_column_type(query, 0) != SQLITE_NULL
            else { return nil }
            let low = Int(sqlite3_column_int(query, 0))
            let high = Int(sqlite3_column_int(query, 1))
            return low <= high ? low...high : nil
        }

        private static func string(_ db: OpaquePointer, _ sql: String) -> String? {
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, sqlite3_step(query) == SQLITE_ROW
            else { return nil }
            return text(query, 0)
        }

        private static func text(_ query: OpaquePointer?, _ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(query, column) else { return nil }
            return String(cString: bytes)
        }
    }

    /// A rectangle in degrees: west, south, east, north. West may be greater than east for
    /// an area across the antimeridian.
    struct ChartBounds: Codable, Equatable, Sendable {
        var west: Double
        var south: Double
        var east: Double
        var north: Double

        init(west: Double, south: Double, east: Double, north: Double) {
            self.west = west
            self.south = south
            self.east = east
            self.north = north
        }

        /// MBTiles `bounds`: "left,bottom,right,top".
        init?(mbtiles text: String) {
            let parts = text.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 4, let west = parts[0], let south = parts[1], let east = parts[2],
                let north = parts[3]
            else { return nil }
            self.init(west: west, south: south, east: east, north: north)
            guard isValid else { return nil }
        }

        var isValid: Bool {
            [west, east].allSatisfy { (-180...180).contains($0) } && (-90...90).contains(south)
                && (-90...90).contains(north) && south < north
        }

        /// Whether the point is inside, edges included.
        func contains(latitude: Double, longitude: Double) -> Bool {
            guard (south...north).contains(latitude) else { return false }
            return west <= east ? (west...east).contains(longitude) : longitude >= west || longitude <= east
        }

        /// Whether the two rectangles share any point.
        func intersects(_ other: ChartBounds) -> Bool {
            guard south <= other.north, other.south <= north else { return false }
            return Self.spans(self).contains { a in Self.spans(other).contains { b in a.0 <= b.1 && b.0 <= a.1 } }
        }

        /// The longitude ranges, two when across the antimeridian.
        private static func spans(_ bounds: ChartBounds) -> [(Double, Double)] {
            bounds.west <= bounds.east ? [(bounds.west, bounds.east)] : [(bounds.west, 180), (-180, bounds.east)]
        }
    }
#endif

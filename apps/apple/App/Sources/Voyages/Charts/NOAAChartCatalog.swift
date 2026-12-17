#if MADEGOOD_VOYAGES
    import Foundation

    /// A NOAA chart region: one MBTiles file of NOAA Chart Display Service (NCDS) raster
    /// charts, derived from NOAA's ENCs. Not for navigation.
    struct ChartRegion: Codable, Equatable, Identifiable, Sendable {
        /// NOAA's name, `ncds_19c`.
        var id: String
        /// When NOAA made the file.
        var edition: Date
        /// The file's size as NOAA lists it, MB.
        var megabytes: Double
        var bounds: ChartBounds

        /// "Region 19c".
        var title: String { Self.title(for: id) }

        static func title(for id: String) -> String {
            "Region \(id.dropFirst("ncds_".count))"
        }

        var bytes: Int64 { Int64(megabytes * 1_000_000) }

        /// Straight from NOAA: never a URL from a response.
        var downloadURL: URL {
            URL(string: "https://distribution.charts.noaa.gov/ncds/mbtiles/\(id).mbtiles")!
        }

        /// NOAA's region names: `ncds_` and two digits, with an optional letter.
        static func isValidID(_ id: String) -> Bool {
            id.wholeMatch(of: /ncds_[0-9]{2}[a-z]?/) != nil
        }
    }

    /// NOAA's list of chart regions (docs/voyage-navigation.md, "Charts"): one request for
    /// every region, so it says nothing about which regions this iPhone has. It names each
    /// region with the date NOAA made its file, its size and its outline. The download page
    /// at distribution.charts.noaa.gov/ncds reads the same list.
    enum NOAAChartCatalog {
        static let url: URL = {
            var components = URLComponents(
                string:
                    "https://gis.charttools.noaa.gov/arcgis/rest/services/MarineChart_Services/ncds_tilecache_metadata/MapServer/0/query"
            )!
            components.queryItems = [
                URLQueryItem(name: "where", value: "1=1"),
                URLQueryItem(name: "outFields", value: "name,date_creat,size"),
                URLQueryItem(name: "returnGeometry", value: "true"),
                URLQueryItem(name: "outSR", value: "4326"),
                URLQueryItem(name: "maxAllowableOffset", value: "0.05"),
                URLQueryItem(name: "geometryPrecision", value: "3"),
                URLQueryItem(name: "f", value: "json"),
            ]
            return components.url!
        }()

        /// The NOAA ENC User Agreement, which covers the data these charts come from.
        static let agreementURL = URL(string: "https://charts.noaa.gov/ENCs/Agreement.shtml")!

        enum CatalogError: Error, Equatable {
            case badResponse
        }

        /// The regions in NOAA's answer, by name. Entries with a name, date, size or outline
        /// that doesn't look like NOAA's are left out; URLs in the answer are never used.
        static func parse(_ data: Data) throws -> [ChartRegion] {
            guard data.count < 2 << 20,
                let decoded = try? JSONDecoder().decode(Response.self, from: data)
            else { throw CatalogError.badResponse }
            var seen = Set<String>()
            let regions = decoded.features.compactMap { feature -> ChartRegion? in
                let attributes = feature.attributes
                guard let id = attributes.name, ChartRegion.isValidID(id), !seen.contains(id),
                    let edition = attributes.created.flatMap(date(from:)),
                    let size = attributes.size, size.isFinite, size > 0, size < 10_000,
                    let bounds = feature.geometry.flatMap(bounds(of:))
                else { return nil }
                seen.insert(id)
                return ChartRegion(id: id, edition: edition, megabytes: size, bounds: bounds)
            }
            return regions.sorted { $0.id < $1.id }
        }

        /// NOAA's dates: "05 28 2024, 17:35", taken as UTC.
        static func date(from text: String) -> Date? {
            dateFormat.date(from: text)
        }

        private static let dateFormat: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "MM dd yyyy, HH:mm"
            return formatter
        }()

        /// The rectangle around a region's outline. NOAA's outlines don't cross the
        /// antimeridian: each stays within -180...180.
        private static func bounds(of geometry: Response.Geometry) -> ChartBounds? {
            let points = (geometry.rings ?? []).joined().filter { $0.count >= 2 }
            guard let first = points.first else { return nil }
            var bounds = ChartBounds(west: first[0], south: first[1], east: first[0], north: first[1])
            for point in points {
                bounds.west = min(bounds.west, point[0])
                bounds.east = max(bounds.east, point[0])
                bounds.south = min(bounds.south, point[1])
                bounds.north = max(bounds.north, point[1])
            }
            return bounds.isValid ? bounds : nil
        }

        private struct Response: Decodable {
            struct Attributes: Decodable {
                var name: String?
                var created: String?
                var size: Double?

                enum CodingKeys: String, CodingKey {
                    case name
                    case created = "date_creat"
                    case size
                }
            }

            struct Geometry: Decodable {
                var rings: [[[Double]]]?
            }

            struct Feature: Decodable {
                var attributes: Attributes
                var geometry: Geometry?
            }

            var features: [Feature]
        }
    }
#endif

#if MADEGOOD_VOYAGES
    import Foundation

    /// A chart on this iPhone: a NOAA region or a file the person imported.
    struct InstalledChart: Codable, Equatable, Identifiable, Sendable {
        enum Source: String, Codable, Sendable {
            case noaa
            case imported
        }

        /// The NOAA region's name (`ncds_19c`), or `imported-` and a UUID.
        var id: String
        var title: String
        var source: Source
        /// When NOAA made the file; unknown for an imported file.
        var edition: Date?
        var bytes: Int64
        var bounds: ChartBounds?
        var installed: Date
        /// The file in the store: the ID and a new suffix for every version, so a new
        /// version never overwrites the file the index names.
        var file: String?

        var fileName: String { file ?? "\(id).mbtiles" }
    }

    /// The charts on this iPhone (docs/voyage-navigation.md, "Charts"): MBTiles files and a
    /// `charts.json` index in an app-owned `Charts` directory in Application Support,
    /// excluded from backup and never synced. Every file is opened and checked before it is
    /// added. Not thread-safe: the chart library uses it on the main actor.
    final class ChartStore {
        enum StoreError: Error, Equatable {
            case notAChart(MBTilesFile.OpenError)
            case unreadable
        }

        let root: URL
        private(set) var charts: [InstalledChart] = []
        private let fileManager = FileManager.default

        init(root: URL) throws {
            self.root = root
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            var directory = root
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try directory.setResourceValues(attributes)
            charts = readIndex().filter { fileManager.fileExists(atPath: url(of: $0).path(percentEncoded: false)) }
            removeLeftovers()
        }

        func url(of chart: InstalledChart) -> URL {
            root.appending(path: chart.fileName, directoryHint: .notDirectory)
        }

        /// Adds the MBTiles file at `file` (moved, not copied) as `chart`, replacing a chart
        /// with the same ID. Throws, removing the file, when it isn't a chart MapKit can draw.
        @discardableResult
        func install(_ file: URL, as chart: InstalledChart) throws -> InstalledChart {
            let staged = root.appending(path: "\(UUID().uuidString).partial", directoryHint: .notDirectory)
            do {
                try fileManager.moveItem(at: file, to: staged)
                var chart = chart
                let opened = try Self.check(staged)
                if chart.bounds == nil { chart.bounds = opened.metadata.bounds }
                chart.file = "\(chart.id)-\(UUID().uuidString.prefix(8)).mbtiles"
                let destination = url(of: chart)
                try fileManager.moveItem(at: staged, to: destination)
                // The index names the new file before the old one goes: a crash in between
                // leaves the old version, or the new one, never a mix of the two.
                let previous = charts.first { $0.id == chart.id }
                let before = charts
                charts.removeAll { $0.id == chart.id }
                charts.append(chart)
                charts.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                do {
                    try writeIndex()
                } catch {
                    charts = before
                    try? fileManager.removeItem(at: destination)
                    throw error
                }
                if let previous, previous.fileName != chart.fileName {
                    try? fileManager.removeItem(at: url(of: previous))
                }
                return chart
            } catch {
                try? fileManager.removeItem(at: staged)
                throw error
            }
        }

        /// Copies an MBTiles file the person chose (in Files, or received by AirDrop) into
        /// the store. The title is the file's own name, else its file name.
        func importFile(from source: URL, now: Date = .now) throws -> InstalledChart {
            let accessing = source.startAccessingSecurityScopedResource()
            defer { if accessing { source.stopAccessingSecurityScopedResource() } }
            let copy = root.appending(path: "\(UUID().uuidString).importing", directoryHint: .notDirectory)
            do {
                try fileManager.copyItem(at: source, to: copy)
            } catch {
                throw StoreError.unreadable
            }
            do {
                let metadata = try Self.check(copy).metadata
                let fallback = source.deletingPathExtension().lastPathComponent
                let title = (metadata.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                    $0.isEmpty ? nil : $0
                }
                let chart = InstalledChart(
                    id: "imported-\(UUID().uuidString)", title: String((title ?? fallback).prefix(80)),
                    source: .imported, edition: nil, bytes: Self.size(of: copy), bounds: metadata.bounds,
                    installed: now)
                return try install(copy, as: chart)
            } catch {
                try? fileManager.removeItem(at: copy)
                throw error
            }
        }

        func delete(_ id: String) throws {
            guard let chart = charts.first(where: { $0.id == id }) else { return }
            let before = charts
            charts.removeAll { $0.id == id }
            do {
                try writeIndex()
            } catch {
                charts = before
                throw error
            }
            try? fileManager.removeItem(at: url(of: chart))
        }

        /// Opens the file as MBTiles MapKit can draw, or throws.
        @discardableResult
        static func check(_ url: URL) throws -> MBTilesFile {
            do {
                return try MBTilesFile(url: url)
            } catch let error as MBTilesFile.OpenError {
                throw StoreError.notAChart(error)
            }
        }

        static func size(of url: URL) -> Int64 {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
            defer { try? handle.close() }
            return Int64((try? handle.seekToEnd()) ?? 0)
        }

        // MARK: Index

        private var indexURL: URL { root.appending(path: "charts.json", directoryHint: .notDirectory) }

        private struct Index: Codable {
            var version = 1
            var charts: [InstalledChart]
        }

        private func readIndex() -> [InstalledChart] {
            guard let data = try? Data(contentsOf: indexURL),
                let index = try? Self.decoder.decode(Index.self, from: data), index.version == 1
            else { return [] }
            return index.charts.filter {
                $0.id.wholeMatch(of: /[A-Za-z0-9_\-]{1,80}/) != nil
                    && $0.fileName.wholeMatch(of: /[A-Za-z0-9_\-]{1,100}\.mbtiles/) != nil
            }
        }

        private func writeIndex() throws {
            let data = try Self.encoder.encode(Index(charts: charts))
            try data.write(to: indexURL, options: .atomic)
        }

        /// Files a crash left behind mid-download or mid-import, and chart files the index
        /// doesn't name.
        private func removeLeftovers() {
            let known = Set(charts.map(\.fileName))
            let names = (try? fileManager.contentsOfDirectory(atPath: root.path(percentEncoded: false))) ?? []
            for name in names where name != "charts.json" && !known.contains(name) {
                try? fileManager.removeItem(at: root.appending(path: name, directoryHint: .notDirectory))
            }
        }

        private static let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }()

        private static let decoder: JSONDecoder = {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return decoder
        }()
    }

    /// How old a chart may be before every chart screen calls it out of date. NOAA
    /// updated its ENCs weekly; its MBTiles stopped changing in May 2024.
    enum ChartAge {
        static let outOfDateAfter: TimeInterval = 180 * 24 * 3600

        static func isOutOfDate(_ edition: Date?, now: Date = .now) -> Bool {
            guard let edition else { return false }
            return now.timeIntervalSince(edition) > outOfDateAfter
        }

        /// The NOAA regions on this iPhone that NOAA has a newer file for.
        static func updates(for charts: [InstalledChart], in regions: [ChartRegion]) -> Set<String> {
            let latest = Dictionary(regions.map { ($0.id, $0.edition) }, uniquingKeysWith: max)
            return Set(
                charts.compactMap { chart in
                    guard chart.source == .noaa, let newest = latest[chart.id] else { return nil }
                    guard let edition = chart.edition else { return chart.id }
                    return newest > edition ? chart.id : nil
                })
        }
    }
#endif

#if MADEGOOD_VOYAGES
    import Foundation
    import ImageIO
    import MapKit
    import UIKit

    /// Chart tiles for `MKMapView` from the charts on this iPhone: never from the network.
    /// The first file that has a tile wins; past a file's deepest zoom, its deepest tile is
    /// cut and enlarged (up to `maxOverzoom` levels), so the chart stays visible zoomed in.
    /// Where no chart has a tile, the overlay draws nothing and Apple's map shows through,
    /// unless `canReplaceMapContent` hides it. Not for navigation.
    final class ChartTileOverlay: MKTileOverlay, @unchecked Sendable {
        static let maxOverzoom = 4
        /// A tile wider or taller than this is treated as missing: chart tiles are 256 or
        /// 512 px, and a small file can declare a huge image that would exhaust memory when
        /// decoded.
        static let maxTilePixels = 1024

        let files: [MBTilesFile]

        init(files: [MBTilesFile], replacesMap: Bool) {
            self.files = files
            super.init(urlTemplate: nil)
            canReplaceMapContent = replacesMap
            minimumZ = files.map(\.metadata.minZoom).min() ?? 0
            maximumZ = min(22, (files.map(\.metadata.maxZoom).max() ?? 0) + Self.maxOverzoom)
        }

        override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, (any Error)?) -> Void) {
            // Empty data: nothing to draw here, and nothing to retry.
            result(Self.tile(z: path.z, x: path.x, y: path.y, from: files) ?? Data(), nil)
        }

        override func url(forTilePath path: MKTileOverlayPath) -> URL {
            // Never used: `loadTile` reads local files. A URL that can't be fetched.
            URL(string: "about:blank")!
        }

        /// The tile at `z`/`x`/`y` (rows from the north): a file's own tile if one has it,
        /// otherwise one cut from the deepest tile above it.
        static func tile(z: Int, x: Int, y: Int, from files: [MBTilesFile]) -> Data? {
            guard z >= 0, z <= 30, x >= 0, y >= 0, x < 1 << z, y < 1 << z else { return nil }
            let area = bounds(z: z, x: x, y: y)
            let candidates = files.filter { $0.metadata.bounds.map { $0.intersects(area) } ?? true }
            for file in candidates where (file.metadata.minZoom...file.metadata.maxZoom).contains(z) {
                if let data = file.tile(z: z, x: x, y: y), isDrawable(data) { return data }
            }
            for file in candidates.sorted(by: { $0.metadata.maxZoom > $1.metadata.maxZoom }) {
                let levels = z - file.metadata.maxZoom
                guard (1...maxOverzoom).contains(levels) else { continue }
                let parent = file.tile(z: file.metadata.maxZoom, x: x >> levels, y: y >> levels)
                let mask = (1 << levels) - 1
                if let parent, isDrawable(parent),
                    let data = enlarge(parent, levels: levels, column: x & mask, row: y & mask)
                {
                    return data
                }
            }
            return nil
        }

        /// Whether the image's header declares a size MapKit can safely decode, read without
        /// decoding it.
        static func isDrawable(_ tile: Data) -> Bool {
            guard let source = CGImageSourceCreateWithData(tile as CFData, nil),
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { return false }
            return (1...maxTilePixels).contains(width) && (1...maxTilePixels).contains(height)
        }

        /// The part of `tile` at `column`, `row` (from the top left) of its 2^levels × 2^levels
        /// grid, enlarged to the tile's own size, as PNG.
        static func enlarge(_ tile: Data, levels: Int, column: Int, row: Int) -> Data? {
            guard let source = CGImageSourceCreateWithData(tile as CFData, nil),
                let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return nil }
            let parts = CGFloat(1 << levels)
            let width = CGFloat(image.width)
            let height = CGFloat(image.height)
            let crop = CGRect(
                x: (CGFloat(column) * width / parts).rounded(.down), y: (CGFloat(row) * height / parts).rounded(.down),
                width: max(1, (width / parts).rounded(.down)), height: max(1, (height / parts).rounded(.down)))
            guard let part = image.cropping(to: crop) else { return nil }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
            return renderer.pngData { context in
                context.cgContext.interpolationQuality = .high
                UIImage(cgImage: part).draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        /// The area a Web Mercator tile covers, in degrees.
        static func bounds(z: Int, x: Int, y: Int) -> ChartBounds {
            let count = Double(1 << z)
            func longitude(_ column: Double) -> Double { column / count * 360 - 180 }
            func latitude(_ row: Double) -> Double {
                atan(sinh(.pi * (1 - 2 * row / count))) * 180 / .pi
            }
            return ChartBounds(
                west: longitude(Double(x)), south: latitude(Double(y + 1)), east: longitude(Double(x + 1)),
                north: latitude(Double(y)))
        }

        /// The tile at zoom `z` that holds the point (rows from the north).
        static func tile(z: Int, latitude: Double, longitude: Double) -> (x: Int, y: Int) {
            let count = Double(1 << z)
            let x = Int(((longitude + 180) / 360 * count).rounded(.down))
            let radians = latitude * .pi / 180
            let y = Int(((1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * count).rounded(.down))
            let last = (1 << z) - 1
            return (min(max(x, 0), last), min(max(y, 0), last))
        }
    }
#endif

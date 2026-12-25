#if MADEGOOD_VOYAGES
    import MapKit
    import SwiftUI

    /// The voyage chart: an `MKMapView` with the charts on this iPhone as a tile overlay (no
    /// tile ever comes from the network), and the route, its waypoints and the boat on top.
    /// SwiftUI's `Map` has no tile overlays. Not for navigation: the screens that show it
    /// add the labels (`ChartLabels`).
    struct VoyageChartView: UIViewRepresentable {
        struct Mark: Equatable {
            var id: UUID
            var name: String
            var number: Int
            var latitude: Double
            var longitude: Double
            var isActive: Bool
        }

        struct Boat: Equatable {
            var latitude: Double
            var longitude: Double
            /// Course over ground, degrees true.
            var course: Double?
        }

        /// Where the camera stays: the boat, north-up (heading 0) or course-up.
        struct Follow: Equatable {
            var latitude: Double
            var longitude: Double
            var heading: Double
        }

        let library: ChartLibrary
        var route: [Mark] = []
        var boat: Boat?
        var follow: Follow?
        /// Shown first, when nothing is followed.
        var initialBounds: ChartBounds?
        var palette: RoutePalette = .day
        var night = false
        var onVisibleBoundsChange: (ChartBounds) -> Void = { _ in }

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeUIView(context: Context) -> MKMapView {
            let map = MKMapView()
            map.delegate = context.coordinator
            map.showsUserLocation = false
            map.pointOfInterestFilter = .excludingAll
            map.showsBuildings = false
            map.isPitchEnabled = false
            map.showsCompass = true
            map.accessibilityIdentifier = "chart.map"
            return map
        }

        func updateUIView(_ map: MKMapView, context: Context) {
            update(map, coordinator: context.coordinator)
        }

        func update(_ map: MKMapView, coordinator: Coordinator) {
            coordinator.isUpdating = true
            defer { coordinator.isUpdating = false }
            coordinator.onVisibleBoundsChange = onVisibleBoundsChange
            coordinator.palette = palette
            coordinator.night = night
            map.overrideUserInterfaceStyle = night ? .dark : .unspecified

            let replaces = library.hidesAppleMap
            if coordinator.revision != library.revision || coordinator.replacesMap != replaces
                || coordinator.night != coordinator.drawnNight
            {
                coordinator.revision = library.revision
                coordinator.replacesMap = replaces
                coordinator.drawnNight = night
                if let old = coordinator.tiles { map.removeOverlay(old) }
                let files = library.tileFiles()
                coordinator.tiles = files.isEmpty ? nil : ChartTileOverlay(files: files, replacesMap: replaces)
                if let tiles = coordinator.tiles { map.insertOverlay(tiles, at: 0, level: .aboveLabels) }
            }

            if coordinator.route != route || coordinator.routeNight != night {
                coordinator.route = route
                coordinator.routeNight = night
                if let line = coordinator.line { map.removeOverlay(line) }
                map.removeAnnotations(map.annotations.filter { $0 is WaypointAnnotation })
                let coordinates = route.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                coordinator.line =
                    coordinates.count > 1 ? MKGeodesicPolyline(coordinates: coordinates, count: coordinates.count) : nil
                if let line = coordinator.line { map.addOverlay(line, level: .aboveLabels) }
                map.addAnnotations(route.map(WaypointAnnotation.init))
            }

            if let boat {
                let coordinate = CLLocationCoordinate2D(latitude: boat.latitude, longitude: boat.longitude)
                if let marker = coordinator.boat {
                    marker.coordinate = coordinate
                    marker.course = boat.course
                } else {
                    let marker = BoatAnnotation(coordinate: coordinate, course: boat.course)
                    coordinator.boat = marker
                    map.addAnnotation(marker)
                }
                coordinator.turnBoat(in: map)
            } else if let marker = coordinator.boat {
                map.removeAnnotation(marker)
                coordinator.boat = nil
            }

            if let follow, follow != coordinator.followed {
                coordinator.followed = follow
                let camera = MKMapCamera(
                    lookingAtCenter: CLLocationCoordinate2D(latitude: follow.latitude, longitude: follow.longitude),
                    fromDistance: coordinator.didPlace ? map.camera.centerCoordinateDistance : 3000, pitch: 0,
                    heading: follow.heading)
                map.setCamera(camera, animated: coordinator.didPlace)
                coordinator.didPlace = true
            } else if !coordinator.didPlace, let initialBounds {
                coordinator.didPlace = true
                map.setVisibleMapRect(
                    Self.mapRect(initialBounds), edgePadding: UIEdgeInsets(top: 40, left: 20, bottom: 40, right: 20),
                    animated: false)
            }
        }

        static func mapRect(_ bounds: ChartBounds) -> MKMapRect {
            let northWest = MKMapPoint(CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.west))
            let southEast = MKMapPoint(CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.east))
            return MKMapRect(
                x: min(northWest.x, southEast.x), y: min(northWest.y, southEast.y),
                width: abs(southEast.x - northWest.x), height: abs(southEast.y - northWest.y))
        }

        @MainActor
        final class Coordinator: NSObject, MKMapViewDelegate {
            var revision = -1
            var replacesMap = false
            var night = false
            var drawnNight = false
            var palette = RoutePalette.day
            var routeNight: Bool?
            var tiles: ChartTileOverlay?
            var line: MKPolyline?
            var route: [Mark] = []
            var boat: BoatAnnotation?
            var followed: Follow?
            var didPlace = false
            /// During `update`. MapKit reports a region change from inside `setCamera`, and
            /// whoever listens may not change SwiftUI state during a view update.
            var isUpdating = false
            var onVisibleBoundsChange: (ChartBounds) -> Void = { _ in }

            func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
                if let tiles = overlay as? ChartTileOverlay {
                    let renderer = MKTileOverlayRenderer(tileOverlay: tiles)
                    // Dimmer at night, for the eyes' dark adaptation.
                    renderer.alpha = night ? 0.45 : 1
                    return renderer
                }
                if let line = overlay as? MKPolyline {
                    let renderer = MKPolylineRenderer(polyline: line)
                    renderer.strokeColor = UIColor(palette.route)
                    renderer.lineWidth = 3
                    renderer.lineCap = .round
                    return renderer
                }
                return MKOverlayRenderer(overlay: overlay)
            }

            func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
                if let waypoint = annotation as? WaypointAnnotation {
                    let view = MKAnnotationView(annotation: waypoint, reuseIdentifier: nil)
                    view.image = Self.dot(
                        number: waypoint.mark.number, active: waypoint.mark.isActive, palette: palette)
                    view.isAccessibilityElement = true
                    view.accessibilityLabel = "Waypoint \(waypoint.mark.number), \(waypoint.mark.name)"
                    view.displayPriority = .required
                    return view
                }
                if annotation is BoatAnnotation {
                    let view = MKAnnotationView(annotation: annotation, reuseIdentifier: nil)
                    view.image = Self.arrow(palette: palette)
                    view.isAccessibilityElement = true
                    view.accessibilityLabel = "Boat"
                    view.displayPriority = .required
                    view.zPriority = .max
                    return view
                }
                return nil
            }

            func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
                turnBoat(in: mapView)
                guard isUpdating else { return reportVisibleBounds(of: mapView) }
                Task { [weak self, weak mapView] in
                    if let mapView { self?.reportVisibleBounds(of: mapView) }
                }
            }

            private func reportVisibleBounds(of mapView: MKMapView) {
                let region = mapView.region
                onVisibleBoundsChange(
                    ChartBounds.visible(
                        latitude: region.center.latitude, longitude: region.center.longitude,
                        latitudeSpan: region.span.latitudeDelta, longitudeSpan: region.span.longitudeDelta))
            }

            /// The arrow points along the course on screen: annotation views don't turn with
            /// the map.
            func turnBoat(in map: MKMapView) {
                guard let boat, let view = map.view(for: boat) else { return }
                let degrees = (boat.course ?? map.camera.heading) - map.camera.heading
                view.transform = CGAffineTransform(rotationAngle: degrees * .pi / 180)
            }

            /// The boat: an arrow pointing up, in the accent color.
            static func arrow(palette: RoutePalette) -> UIImage? {
                let symbol = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
                guard let image = UIImage(systemName: "location.north.fill", withConfiguration: symbol) else {
                    return nil
                }
                return UIGraphicsImageRenderer(size: image.size).image { _ in
                    image.withTintColor(UIColor(palette.accent)).draw(at: .zero)
                }
            }

            static func dot(number: Int, active: Bool, palette: RoutePalette) -> UIImage {
                let size = CGSize(width: 26, height: 26)
                return UIGraphicsImageRenderer(size: size).image { _ in
                    let circle = UIBezierPath(ovalIn: CGRect(origin: .zero, size: size).insetBy(dx: 1.5, dy: 1.5))
                    UIColor(active ? palette.accent : palette.capsule).setFill()
                    circle.fill()
                    UIColor(palette.accent).setStroke()
                    circle.lineWidth = 2
                    circle.stroke()
                    let text = "\(number)" as NSString
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 12, weight: .bold),
                        .foregroundColor: active ? UIColor.white : UIColor(palette.primary),
                    ]
                    let textSize = text.size(withAttributes: attributes)
                    text.draw(
                        at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
                        withAttributes: attributes)
                }
            }
        }

        final class WaypointAnnotation: NSObject, MKAnnotation {
            let mark: Mark
            let coordinate: CLLocationCoordinate2D
            var title: String? { mark.name }

            init(_ mark: Mark) {
                self.mark = mark
                coordinate = CLLocationCoordinate2D(latitude: mark.latitude, longitude: mark.longitude)
            }
        }

        final class BoatAnnotation: NSObject, MKAnnotation {
            @objc dynamic var coordinate: CLLocationCoordinate2D
            var course: Double?

            init(coordinate: CLLocationCoordinate2D, course: Double?) {
                self.coordinate = coordinate
                self.course = course
            }
        }
    }

    /// The labels every chart screen carries: "Not for navigation", and the source and
    /// edition date of the charts in view, with "out of date" when they are old.
    struct ChartLabels: View {
        let charts: [InstalledChart]
        var palette: RoutePalette = .day
        var now: Date = .now

        var body: some View {
            if !charts.isEmpty {
                Text(text)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isOutOfDate ? AnyShapeStyle(palette.warning.opacity(0.9)) : AnyShapeStyle(palette.capsule),
                        in: Capsule()
                    )
                    .foregroundStyle(isOutOfDate ? Color.black : palette.primary)
                    .accessibilityIdentifier("chart.source")
            }
        }

        private var oldest: Date? { charts.compactMap(\.edition).min() }
        private var isOutOfDate: Bool { ChartAge.isOutOfDate(oldest, now: now) }

        private var text: String {
            Self.text(for: charts, now: now)
        }

        /// "NOAA chart · May 2024 · out of date", "Imported chart", "NOAA and imported charts".
        static func text(for charts: [InstalledChart], now: Date = .now) -> String {
            let sources = Set(charts.map(\.source))
            var parts: [String] = []
            switch (sources.contains(.noaa), sources.contains(.imported)) {
            case (true, true): parts.append("NOAA and imported charts")
            case (true, false): parts.append(charts.count == 1 ? "NOAA chart" : "NOAA charts")
            default: parts.append(charts.count == 1 ? "Imported chart" : "Imported charts")
            }
            let oldest = charts.compactMap(\.edition).min()
            if let oldest {
                parts.append(oldest.formatted(.dateTime.month(.abbreviated).year()))
                if ChartAge.isOutOfDate(oldest, now: now) { parts.append("out of date") }
            }
            return parts.joined(separator: " · ")
        }
    }
#endif

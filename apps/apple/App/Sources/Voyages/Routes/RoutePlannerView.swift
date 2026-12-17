#if MADEGOOD_VOYAGES
    import MapKit
    import SwiftUI
    import WaterKit

    /// Plans one route on the map: tap to add a waypoint (after the selected one, else at the
    /// end), drag a waypoint to move it, insert one halfway along a leg, delete or reverse.
    /// Shows each leg's distance and initial course (degrees true), the total distance and the
    /// time at a planned speed. Not for navigation.
    struct RoutePlannerView: View {
        let id: UUID
        let library: RouteLibrary
        @State private var camera: MapCameraPosition = .automatic
        @State private var selected: UUID?
        /// A waypoint being dragged and where it is now; saved when the drag ends.
        @State private var drag: (id: UUID, coordinate: CLLocationCoordinate2D)?
        @State private var renaming = false
        @State private var name = ""
        @State private var share: SessionDetailView.ShareFile?
        @State private var confirmingDelete = false
        @State private var following = false
        @State private var needsLeg = false
        @Environment(\.dismiss) private var dismiss
        /// The planned speed, m/s (SI), kept between routes. 5 kn to start.
        @AppStorage("routes.plannedSpeed") private var plannedSpeed = 5 * 1852 / 3600.0

        private static let mapSpace = "routePlannerMap"
        private var display: LiveDisplay { UserSettings.display(for: .sailing) }

        var body: some View {
            if let route = library.route(id) {
                let waypoints = library.waypoints(of: id)
                VStack(spacing: 0) {
                    map(waypoints)
                        .frame(maxHeight: .infinity)
                    list(route, waypoints)
                        .frame(maxHeight: .infinity)
                }
                .background(Theme.canvas)
                .navigationTitle(route.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar(route, waypoints) }
                .alert("Rename Route", isPresented: $renaming) {
                    TextField("Route name", text: $name)
                    Button("Rename") { library.rename(id, to: name) }
                    Button("Cancel", role: .cancel) {}
                }
                .alert("Delete “\(route.name)”?", isPresented: $confirmingDelete) {
                    Button("Delete Route", role: .destructive) {
                        library.delete(id)
                        dismiss()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Its waypoints are deleted too, unless another route uses them.")
                }
                .sheet(item: $share) { file in
                    ShareSheet(url: file.url) { ExportFiles.discard(file.url) }
                }
                .alert("Start a Voyage Leg", isPresented: $needsLeg) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(
                        "Following a route uses the positions of the active voyage leg. Start a leg, then follow the route."
                    )
                }
                .navigationDestination(isPresented: $following) { RouteFollowView(navigator: .shared) }
            } else {
                ContentUnavailableView("Route Deleted", systemImage: "trash")
            }
        }

        // MARK: Map

        private func map(_ waypoints: [Waypoint]) -> some View {
            MapReader { proxy in
                Map(position: $camera) {
                    let coordinates = waypoints.map(coordinate(of:))
                    if coordinates.count > 1 {
                        MapPolyline(coordinates: coordinates, contourStyle: .geodesic)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    }
                    ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        Annotation(waypoint.name, coordinate: coordinate(of: waypoint), anchor: .center) {
                            marker(number: index + 1, isSelected: selected == waypoint.id)
                                .gesture(dragGesture(for: waypoint, proxy: proxy))
                                .onTapGesture { selected = selected == waypoint.id ? nil : waypoint.id }
                                .accessibilityLabel(waypoint.name)
                                .accessibilityValue("Waypoint \(index + 1)")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityIdentifier("planner.marker")
                        }
                    }
                }
                .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
                .coordinateSpace(.named(Self.mapSpace))
                .onTapGesture(coordinateSpace: .local) { point in
                    guard let coordinate = proxy.convert(point, from: .local) else { return }
                    add(at: coordinate, to: waypoints)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("planner.map")
                .overlay(alignment: .bottomLeading) {
                    Text("Not for navigation")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.thinMaterial, in: Capsule())
                        .padding(8)
                        .accessibilityIdentifier("planner.notForNavigation")
                }
                .overlay(alignment: .top) {
                    if waypoints.isEmpty {
                        Text("Tap the map to add waypoints.")
                            .font(.callout)
                            .padding(8)
                            .background(.thinMaterial, in: Capsule())
                            .padding(8)
                    }
                }
            }
        }

        private func marker(number: Int, isSelected: Bool) -> some View {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(isSelected ? Color.accentColor : .white)
                .frame(minWidth: 26, minHeight: 26)
                .background(isSelected ? .white : Color.accentColor, in: Circle())
                .overlay(Circle().strokeBorder(isSelected ? Color.accentColor : .white, lineWidth: 2))
                .shadow(radius: 1)
                // A bigger target than the marker, for wet fingers.
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }

        private func dragGesture(for waypoint: Waypoint, proxy: MapProxy) -> some Gesture {
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.mapSpace))
                .onChanged { value in
                    if let coordinate = proxy.convert(value.location, from: .named(Self.mapSpace)) {
                        drag = (waypoint.id, coordinate)
                    }
                }
                .onEnded { value in
                    defer { drag = nil }
                    guard let coordinate = proxy.convert(value.location, from: .named(Self.mapSpace)) else { return }
                    library.moveWaypoint(
                        waypoint.id, in: id, latitude: coordinate.latitude, longitude: coordinate.longitude)
                }
        }

        private func coordinate(of waypoint: Waypoint) -> CLLocationCoordinate2D {
            if let drag, drag.id == waypoint.id { return drag.coordinate }
            return CLLocationCoordinate2D(latitude: waypoint.latitude, longitude: waypoint.longitude)
        }

        /// Adds a waypoint after the selected one (and selects it), else at the end.
        private func add(at coordinate: CLLocationCoordinate2D, to waypoints: [Waypoint]) {
            let index = selected.flatMap { selected in waypoints.firstIndex { $0.id == selected } }.map { $0 + 1 }
            let added = library.addWaypoint(
                to: id, latitude: coordinate.latitude, longitude: coordinate.longitude, at: index)
            if index != nil, let added { selected = added.id }
        }

        // MARK: List

        private func list(_ route: Route, _ waypoints: [Waypoint]) -> some View {
            let legs = RouteLeg.legs(of: waypoints)
            return ThemedList {
                if let error = library.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                Section {
                    LabeledContent("Distance", value: display.distance.display(RouteLeg.length(of: waypoints)).text)
                        .accessibilityIdentifier("planner.totalDistance")
                    Stepper(value: plannedSpeedInDisplayUnit, in: speedRange, step: speedStep) {
                        LabeledContent("Planned speed", value: display.speed.display(plannedSpeed).text)
                    }
                    .accessibilityIdentifier("planner.plannedSpeed")
                    LabeledContent("Time at planned speed", value: duration(of: waypoints))
                        .accessibilityIdentifier("planner.plannedTime")
                } footer: {
                    Text("Legs are great circles. Courses are degrees true. Not for navigation.")
                }
                Section("Waypoints") {
                    ForEach(Array(waypoints.enumerated()), id: \.element.id) { index, waypoint in
                        waypointRow(index: index, waypoint: waypoint, leg: index > 0 ? legs[index - 1] : nil)
                            .swipeActions(edge: .trailing) {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    if selected == waypoint.id { selected = nil }
                                    library.removeWaypoint(at: index, from: id)
                                }
                            }
                            .swipeActions(edge: .leading) {
                                if index > 0 {
                                    Button("Insert Before", systemImage: "plus.circle") {
                                        library.insertWaypoint(inLeg: index - 1, of: id)
                                    }
                                    .tint(.accentColor)
                                }
                            }
                    }
                }
            }
        }

        private func waypointRow(index: Int, waypoint: Waypoint, leg: RouteLeg?) -> some View {
            Button {
                selected = selected == waypoint.id ? nil : waypoint.id
            } label: {
                HStack {
                    Text("\(index + 1)")
                        .font(.caption.weight(.bold))
                        .monospacedDigit()
                        .frame(width: 24)
                    VStack(alignment: .leading) {
                        Text(waypoint.name)
                        if let leg {
                            Text(legText(leg))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Start").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if selected == waypoint.id {
                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityValue(selected == waypoint.id ? "Selected" : "")
            .accessibilityIdentifier("planner.waypoint")
        }

        private func legText(_ leg: RouteLeg) -> String {
            let distance = display.distance.display(leg.distance).text
            guard let course = leg.initialCourse else { return distance }
            return "\(distance) · \(Self.courseText(course))"
        }

        /// A course in whole degrees true, 000°T to 359°T.
        nonisolated static func courseText(_ degrees: Double) -> String {
            let whole = Int(degrees.rounded()) % 360
            return String(format: "%03d°T", whole < 0 ? whole + 360 : whole)
        }

        // MARK: Planned speed

        private var plannedSpeedInDisplayUnit: Binding<Double> {
            Binding(
                get: { display.speed.fromSI(plannedSpeed) },
                // Whole steps in the shown unit, whatever the stored value was.
                set: { plannedSpeed = display.speed.toSI(($0 / speedStep).rounded() * speedStep) })
        }

        private var speedStep: Double { 0.5 }
        private var speedRange: ClosedRange<Double> { 0.5...60 }

        private func duration(of waypoints: [Waypoint]) -> String {
            guard waypoints.count > 1, let seconds = RouteLeg.duration(of: waypoints, at: plannedSpeed) else {
                return "–"
            }
            return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))
        }

        // MARK: Following

        /// Follows this route from its first waypoint, with the active leg's positions.
        private func follow(_ route: Route, _ waypoints: [Waypoint]) {
            let navigator = RouteNavigator.shared
            if navigator.routeID == id {
                following = true
                return
            }
            guard VoyageRecorder.shared.activeLeg != nil else {
                needsLeg = true
                return
            }
            navigator.start(routeID: id, name: route.name, waypoints: waypoints)
            following = true
        }

        // MARK: Toolbar

        @ToolbarContentBuilder
        private func toolbar(_ route: Route, _ waypoints: [Waypoint]) -> some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                Menu("Route", systemImage: "ellipsis.circle") {
                    Button("Follow Route", systemImage: "location.north.line") { follow(route, waypoints) }
                        .disabled(waypoints.isEmpty)
                    Button("Rename", systemImage: "pencil") {
                        name = route.name
                        renaming = true
                    }
                    Button("Reverse", systemImage: "arrow.left.arrow.right") { library.reverse(id) }
                        .disabled(waypoints.count < 2)
                    Button("Export GPX", systemImage: "square.and.arrow.up") {
                        if let url = library.exportFile(for: id) { share = .init(url: url) }
                    }
                    .disabled(waypoints.isEmpty)
                    Button("Delete Route", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                }
                .accessibilityIdentifier("planner.menu")
            }
        }
    }
#endif

#if MADEGOOD_VOYAGES
    import MapKit
    import SwiftUI
    import WaterKit

    /// The voyage dashboard while following a route: the chart (north-up or course-up), the
    /// next waypoint, bearing and distance to it, the cross-track error with the side to
    /// steer, VMC, and ETAs for the waypoint and the route's end. Readings show their age once
    /// stale, and alarms show in a banner. Not for navigation.
    struct RouteFollowView: View {
        let navigator: RouteNavigator
        @State private var camera: MapCameraPosition = .automatic
        @State private var cameraDistance: Double = 3000
        @State private var showingSettings = false
        @State private var confirmingStop = false
        @State private var chartBounds: ChartBounds?
        private let charts = ChartLibrary.shared
        @Environment(\.dismiss) private var dismiss

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }
        private var settings: RouteFollowSettings { navigator.settings }
        private var palette: RoutePalette { settings.nightPalette ? .night : .day }

        var body: some View {
            if navigator.isFollowing {
                VStack(spacing: 0) {
                    map
                        .frame(maxHeight: .infinity)
                    panel
                }
                .background(palette.background)
                .foregroundStyle(palette.primary)
                .tint(palette.accent)
                .preferredColorScheme(settings.nightPalette ? .dark : nil)
                .navigationTitle(navigator.routeName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(settings.nightPalette ? Color.black : Color.clear, for: .navigationBar)
                .toolbar { toolbar }
                // The whole screen for the readings and controls.
                .toolbar(.hidden, for: .tabBar)
                .sheet(isPresented: $showingSettings) {
                    NavigationStack { RouteFollowSettingsView(navigator: navigator) }
                        .preferredColorScheme(settings.nightPalette ? .dark : nil)
                }
                .alert("Stop following “\(navigator.routeName)”?", isPresented: $confirmingStop) {
                    Button("Stop Following", role: .destructive) {
                        navigator.stop()
                        dismiss()
                    }
                    Button("Cancel", role: .cancel) {}
                }
                .onAppear { charts.open() }
                .onChange(of: navigator.position) { followBoat() }
                .onChange(of: settings.orientation) { followBoat() }
            } else {
                ContentUnavailableView(
                    "Not Following a Route", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                    description: Text("Choose Follow Route in a route’s menu during a voyage leg."))
            }
        }

        // MARK: Chart

        /// NOAA or imported charts when this iPhone has any (`VoyageChartView`), else
        /// Apple's map.
        @ViewBuilder private var map: some View {
            if charts.hasCharts {
                chartMap
            } else {
                appleMap
            }
        }

        private var chartMap: some View {
            VoyageChartView(
                library: charts,
                route: navigator.waypoints.enumerated().map { index, waypoint in
                    VoyageChartView.Mark(
                        id: waypoint.id, name: waypoint.name, number: index + 1, latitude: waypoint.latitude,
                        longitude: waypoint.longitude, isActive: index == navigator.activeIndex && !navigator.isFinished
                    )
                },
                boat: navigator.position.map {
                    VoyageChartView.Boat(latitude: $0.latitude, longitude: $0.longitude, course: $0.course)
                },
                follow: navigator.position.map {
                    VoyageChartView.Follow(
                        latitude: $0.latitude, longitude: $0.longitude,
                        heading: settings.orientation == .courseUp ? ($0.course ?? 0) : 0)
                },
                palette: palette, night: settings.nightPalette,
                onVisibleBoundsChange: { chartBounds = $0 }
            )
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    notForNavigation
                    ChartLabels(charts: chartBounds.map(charts.charts(in:)) ?? charts.charts, palette: palette)
                }
                .padding(8)
            }
            .overlay(alignment: .bottomTrailing) { orientationLabel }
        }

        private var notForNavigation: some View {
            Text("Not for navigation")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.capsule, in: Capsule())
                .foregroundStyle(palette.primary)
                .accessibilityIdentifier("follow.notForNavigation")
        }

        private var orientationLabel: some View {
            Text(settings.orientation == .courseUp ? "Course up" : "North up")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.capsule, in: Capsule())
                .foregroundStyle(palette.primary)
                .padding(8)
                .accessibilityIdentifier("follow.orientationLabel")
        }

        private var appleMap: some View {
            Map(position: $camera) {
                let coordinates = navigator.waypoints.map(Self.coordinate(of:))
                if coordinates.count > 1 {
                    MapPolyline(coordinates: coordinates, contourStyle: .geodesic)
                        .stroke(palette.route, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                }
                ForEach(Array(navigator.waypoints.enumerated()), id: \.element.id) { index, waypoint in
                    Annotation(waypoint.name, coordinate: Self.coordinate(of: waypoint), anchor: .center) {
                        WaypointDot(
                            number: index + 1, isActive: index == navigator.activeIndex && !navigator.isFinished,
                            palette: palette)
                    }
                }
                if let position = navigator.position {
                    Annotation(
                        "Boat",
                        coordinate: CLLocationCoordinate2D(latitude: position.latitude, longitude: position.longitude),
                        anchor: .center
                    ) {
                        Image(systemName: "location.north.fill")
                            .font(.title2)
                            .foregroundStyle(palette.accent)
                            .rotationEffect(.degrees(boatRotation(course: position.course)))
                            .accessibilityLabel("Boat")
                    }
                }
            }
            .mapStyle(.standard(emphasis: settings.nightPalette ? .muted : .automatic))
            .onMapCameraChange(frequency: .onEnd) { context in cameraDistance = context.camera.distance }
            .overlay(alignment: .topLeading) { notForNavigation.padding(8) }
            // Bottom corner: course-up puts the map's compass in the top one.
            .overlay(alignment: .bottomTrailing) { orientationLabel }
        }

        /// North-up: the arrow turns with the course. Course-up: the chart turns, the arrow
        /// points up.
        private func boatRotation(course: Double?) -> Double {
            guard settings.orientation == .northUp else { return 0 }
            return course ?? 0
        }

        private func followBoat() {
            guard let position = navigator.position else { return }
            let heading = settings.orientation == .courseUp ? (position.course ?? 0) : 0
            camera = .camera(
                MapCamera(
                    centerCoordinate: CLLocationCoordinate2D(
                        latitude: position.latitude, longitude: position.longitude),
                    distance: cameraDistance, heading: heading))
        }

        private static func coordinate(of waypoint: Waypoint) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: waypoint.latitude, longitude: waypoint.longitude)
        }

        // MARK: Panel

        private var panel: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    alarmBanner
                    if navigator.isFinished {
                        finished
                    } else {
                        header
                        tiles
                        InstrumentTiles(feed: .shared, speed: { display.speed($0) }, secondary: palette.secondary)
                        if let reading = navigator.reading, reading.isStale {
                            Label(
                                "Last fix \(Int(reading.positionAge.rounded())) s ago",
                                systemImage: "location.slash"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.warning)
                            .accessibilityIdentifier("follow.stale")
                        }
                        controls
                    }
                    if let banner = navigator.banner {
                        Text("\(banner.text) \(banner.at, format: .dateTime.hour().minute())")
                            .font(.footnote)
                            .foregroundStyle(palette.secondary)
                            .accessibilityIdentifier("follow.lastAlarm")
                    }
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(palette.secondary)
                }
                .padding()
            }
            .frame(maxHeight: .infinity)
        }

        @ViewBuilder private var alarmBanner: some View {
            if navigator.isGPSLost {
                alarmLabel("GPS lost. Readings are not current.", systemImage: "location.slash.fill")
            } else if navigator.isOffCourse, let reading = navigator.reading, let crossTrack = reading.crossTrack {
                let steer = reading.steer.map { $0 == .port ? " · Steer port" : " · Steer starboard" } ?? ""
                alarmLabel(
                    "Off course · \(display.distance(abs(crossTrack)))\(steer)",
                    systemImage: "exclamationmark.triangle.fill")
            }
        }

        private func alarmLabel(_ text: String, systemImage: String) -> some View {
            Label(text, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(palette.warning.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(palette.warning)
                .accessibilityIdentifier("follow.alarm")
        }

        private var finished: some View {
            VStack(alignment: .leading, spacing: 8) {
                Label("Route finished", systemImage: "flag.checkered")
                    .font(.title2.weight(.bold))
                    .accessibilityIdentifier("follow.finished")
                if let last = navigator.waypoints.last {
                    Text("Arrived at \(last.name).").foregroundStyle(palette.secondary)
                }
                HStack {
                    Button("Follow Again") { navigator.select(0) }
                        .buttonStyle(.bordered)
                    Button("Stop Following", role: .destructive) { confirmingStop = true }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("follow.stop")
                }
            }
        }

        private var header: some View {
            let index = navigator.activeIndex
            let name = navigator.waypoints.indices.contains(index) ? navigator.waypoints[index].name : "–"
            return HStack(alignment: .firstTextBaseline) {
                Text("To \(name)")
                    .font(.title2.weight(.bold))
                    .accessibilityIdentifier("follow.waypoint")
                Spacer()
                Text("\(index + 1) of \(navigator.waypoints.count)")
                    .font(.subheadline)
                    .foregroundStyle(palette.secondary)
            }
        }

        private var tiles: some View {
            let reading = navigator.reading
            return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    tile("Bearing", bearingText(reading), id: "follow.bearing")
                    tile("Distance", reading.map { display.distance($0.distance) } ?? "–", id: "follow.distance")
                }
                GridRow {
                    tile("Cross-track", crossTrackText(reading), id: "follow.crossTrack")
                    tile("VMC", display.speed(reading?.vmc), id: "follow.vmc")
                }
                GridRow {
                    tile("ETA waypoint", etaText(reading?.waypointArrivalTime), id: "follow.etaWaypoint")
                    tile("ETA end", etaText(reading?.endArrivalTime), id: "follow.etaEnd")
                }
            }
            .opacity(reading?.isStale == true ? 0.55 : 1)
        }

        private func tile(_ title: String, _ value: String, id: String) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(palette.secondary)
                Text(value).font(.title3.weight(.semibold).monospacedDigit())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(id)
        }

        private var controls: some View {
            HStack {
                Button("Previous", systemImage: "backward.end") { navigator.select(navigator.activeIndex - 1) }
                    .disabled(navigator.activeIndex == 0)
                    .accessibilityIdentifier("follow.previous")
                Button("Restart Leg", systemImage: "arrow.counterclockwise") { navigator.restartLeg() }
                    .accessibilityIdentifier("follow.restartLeg")
                Button("Next", systemImage: "forward.end") { navigator.select(navigator.activeIndex + 1) }
                    .disabled(navigator.activeIndex >= navigator.waypoints.count - 1)
                    .accessibilityIdentifier("follow.next")
                Spacer()
                Button("Stop", systemImage: "stop.circle", role: .destructive) { confirmingStop = true }
                    .accessibilityIdentifier("follow.stop")
            }
            .labelStyle(.iconOnly)
            .font(.title2)
            .buttonStyle(.bordered)
        }

        private var footer: String {
            var parts = ["Not for navigation."]
            if settings.reference == .magnetic, let reading = navigator.reading,
                let shown = navigator.bearing(of: reading)
            {
                if !shown.isMagnetic {
                    parts.append("Magnetic bearings aren’t available here, so bearings are true.")
                } else if shown.isCaution {
                    parts.append("Near the magnetic pole the compass can be unreliable.")
                }
            }
            parts.append("Times to go use VMC over the last 30 s.")
            return parts.joined(separator: " ")
        }

        // MARK: Text

        private func bearingText(_ reading: RouteReading?) -> String {
            guard let reading else { return "–" }
            return navigator.bearing(of: reading)?.text ?? "–"
        }

        private func crossTrackText(_ reading: RouteReading?) -> String {
            guard let reading, let crossTrack = reading.crossTrack else { return "–" }
            guard let steer = reading.steer else { return "On the leg" }
            return "\(display.distance(abs(crossTrack))) · \(steer == .port ? "steer port" : "steer stbd")"
        }

        /// The arrival time (Unix s, the fix's time plus the time to go, so it holds still
        /// between fixes) and the time left until it.
        private func etaText(_ arrival: Double?) -> String {
            guard let arrival else { return "–" }
            let date = Date(timeIntervalSince1970: arrival)
            let toGo = Duration.seconds(max(0, date.timeIntervalSinceNow).rounded()).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .narrow))
            return "\(date.formatted(.dateTime.hour().minute())) · \(toGo)"
        }

        // MARK: Toolbar

        @ToolbarContentBuilder private var toolbar: some ToolbarContent {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(
                    settings.orientation == .courseUp ? "North Up" : "Course Up",
                    systemImage: settings.orientation == .courseUp ? "location.north.line" : "location.north.line.fill"
                ) {
                    navigator.settings.orientation = settings.orientation == .courseUp ? .northUp : .courseUp
                }
                .accessibilityIdentifier("follow.orientation")
                Button(
                    settings.nightPalette ? "Day Palette" : "Night Palette",
                    systemImage: settings.nightPalette ? "sun.max" : "moon"
                ) {
                    navigator.settings.nightPalette.toggle()
                }
                .accessibilityIdentifier("follow.night")
                Button("Settings", systemImage: "gearshape") { showingSettings = true }
                    .accessibilityIdentifier("follow.settings")
            }
        }
    }

    /// The dashboard's colors: the system's by day, red on black at night.
    struct RoutePalette {
        var background: Color
        var primary: Color
        var secondary: Color
        var accent: Color
        var warning: Color
        var route: Color
        var capsule: Color

        static let day = RoutePalette(
            background: Theme.canvas, primary: .primary, secondary: .secondary, accent: .accentColor,
            warning: .orange, route: .accentColor, capsule: Color(.systemBackground).opacity(0.85))

        /// Dim reds only, so the eyes keep their dark adaptation.
        static let night = RoutePalette(
            background: .black, primary: Color(red: 0.9, green: 0.15, blue: 0.1),
            secondary: Color(red: 0.65, green: 0.1, blue: 0.08), accent: Color(red: 0.9, green: 0.15, blue: 0.1),
            warning: Color(red: 1, green: 0.25, blue: 0.15), route: Color(red: 0.75, green: 0.1, blue: 0.08),
            capsule: Color.black.opacity(0.8))
    }

    private struct WaypointDot: View {
        let number: Int
        let isActive: Bool
        let palette: RoutePalette

        var body: some View {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .frame(width: 24, height: 24)
                .background(isActive ? palette.accent : palette.capsule, in: Circle())
                .foregroundStyle(isActive ? Color.white : palette.primary)
                .overlay(Circle().stroke(palette.accent, lineWidth: 2))
        }
    }

    /// Bearings, chart orientation, night palette and alarms for following a route.
    struct RouteFollowSettingsView: View {
        @Bindable var navigator: RouteNavigator
        @Environment(\.dismiss) private var dismiss

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }
        private static let limits: [Double] = [25, 50, 100, 200, 500, 1000, 2000]

        var body: some View {
            Form {
                Section {
                    Picker("Bearings", selection: $navigator.settings.reference) {
                        Text("True").tag(RouteFollowSettings.Reference.trueNorth)
                        Text("Magnetic").tag(RouteFollowSettings.Reference.magnetic)
                    }
                    .accessibilityIdentifier("follow.reference")
                    Picker("Chart", selection: $navigator.settings.orientation) {
                        Text("North Up").tag(RouteFollowSettings.Orientation.northUp)
                        Text("Course Up").tag(RouteFollowSettings.Orientation.courseUp)
                    }
                    Toggle("Night Palette", isOn: $navigator.settings.nightPalette)
                } footer: {
                    Text(
                        "Magnetic bearings use the World Magnetic Model 2025. Where the compass is unreliable, near the magnetic poles, bearings stay true."
                    )
                }
                Section {
                    Toggle("Off Course", isOn: $navigator.settings.alarms.offCourse)
                        .accessibilityIdentifier("follow.alarmOffCourse")
                    Picker("Off-Course Limit", selection: $navigator.settings.alarms.offCourseLimit) {
                        ForEach(Self.limits, id: \.self) { limit in
                            Text(display.distance(limit)).tag(limit)
                        }
                    }
                    .disabled(!navigator.settings.alarms.offCourse)
                    Toggle("Arrivals", isOn: $navigator.settings.alarms.arrival)
                    Toggle("Lost GPS", isOn: $navigator.settings.alarms.gpsLost)
                    Toggle("Speak Alarms", isOn: $navigator.settings.speakAlarms)
                } header: {
                    Text("Alarms")
                } footer: {
                    Text(
                        "Off course after 5 s beyond the limit; lost GPS after 10 s without a fix. Both repeat every minute while they last. Man overboard and the anchor alarm come first. Not for navigation."
                    )
                }
            }
            .navigationTitle("Following")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
#endif

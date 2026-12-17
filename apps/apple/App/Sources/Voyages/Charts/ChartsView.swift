#if MADEGOOD_VOYAGES
    import MapKit
    import SwiftUI
    import UniformTypeIdentifiers

    /// The charts on this iPhone: download a NOAA region before sailing, import an MBTiles
    /// file, look for updates, view them. Not for navigation.
    struct ChartsView: View {
        @Bindable var library: ChartLibrary
        @State private var picking = false
        @State private var importing = false

        var body: some View {
            ThemedList {
                if let error = library.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("charts.error")
                }
                if let download = library.download {
                    Section("Downloading") {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(ChartRegion.title(for: download.regionID))
                                ProgressView(value: download.fraction)
                            }
                            Button("Cancel", role: .cancel, action: library.cancelDownload)
                                .buttonStyle(.borderless)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("charts.downloading")
                    }
                }
                Section {
                    if library.charts.isEmpty {
                        ContentUnavailableView(
                            "No Charts", systemImage: "map",
                            description: Text(
                                "Download a region before you sail. Charts work with no connection once they are on this iPhone."
                            ))
                    } else {
                        ForEach(library.charts) { chart in
                            row(chart)
                                .swipeActions {
                                    Button("Delete", systemImage: "trash", role: .destructive) {
                                        library.delete(chart.id)
                                    }
                                }
                        }
                    }
                } header: {
                    Text("On This iPhone")
                } footer: {
                    Text(
                        "Not for navigation. NOAA’s chart files last changed in May 2024, so they miss later changes to buoys, depths and hazards."
                    )
                }
                if library.hasCharts {
                    Section {
                        NavigationLink {
                            ChartViewerView(library: library)
                        } label: {
                            Label("View Charts", systemImage: "map")
                        }
                        .accessibilityIdentifier("charts.view")
                    }
                }
                Section {
                    Button("Download a Region", systemImage: "arrow.down.circle") { picking = true }
                        .disabled(!library.isAvailable || library.download != nil)
                        .accessibilityIdentifier("charts.downloadRegion")
                    Button("Import MBTiles File", systemImage: "square.and.arrow.down") { importing = true }
                        .disabled(!library.isAvailable)
                        .accessibilityIdentifier("charts.import")
                } footer: {
                    Text(ChartsView.privacyText)
                }
                Section {
                    Toggle("Check for Updates", isOn: $library.checksForUpdates)
                        .accessibilityIdentifier("charts.checkForUpdates")
                } footer: {
                    Text(
                        "Once a day while this screen is open, on Wi-Fi only: one request to NOAA lists every region, so it doesn’t show which ones you have."
                    )
                }
                Section {
                    Toggle("Charts Only", isOn: $library.hidesAppleMap)
                        .accessibilityIdentifier("charts.hideAppleMap")
                } footer: {
                    Text(
                        "Hides Apple’s map under the charts, so the chart screens load no map from Apple. Outside your charts the screen stays blank."
                    )
                }
            }
            .navigationTitle("Charts")
            .task {
                library.open()
                await library.checkForUpdatesIfDue()
            }
            .sheet(isPresented: $picking) {
                NavigationStack { ChartRegionPicker(library: library) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: Self.mbtilesTypes) { result in
                guard case .success(let url) = result else { return }
                library.importFile(from: url)
            }
        }

        /// The disclosure on the download screens (docs/voyage-navigation.md, "Privacy").
        static let privacyText =
            "Charts download directly from NOAA, which sees your IP address and which region you download. Nothing is sent while you sail."

        /// MBTiles files: the type for the extension when the system knows one, and any data.
        static var mbtilesTypes: [UTType] {
            [UTType(filenameExtension: "mbtiles"), .data].compactMap { $0 }
        }

        private func row(_ chart: InstalledChart) -> some View {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chart.title)
                    Text(Self.summary(chart))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if ChartAge.isOutOfDate(chart.edition) {
                        Label("Out of date", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                if library.updatesAvailable.contains(chart.id),
                    let region = library.regions.first(where: { $0.id == chart.id })
                {
                    Button("Update") { library.download(region) }
                        .buttonStyle(.bordered)
                        .disabled(library.download != nil)
                        .accessibilityIdentifier("charts.update")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("charts.chart.\(chart.id)")
        }

        /// "NOAA · 28 May 2024 · 230 MB", "Imported · 12 MB".
        static func summary(_ chart: InstalledChart) -> String {
            var parts = [chart.source == .noaa ? "NOAA" : "Imported"]
            if let edition = chart.edition { parts.append(edition.formatted(date: .abbreviated, time: .omitted)) }
            parts.append(chart.bytes.formatted(.byteCount(style: .file)))
            return parts.joined(separator: " · ")
        }
    }

    /// NOAA's regions on a map and in a list: tap one to download it.
    struct ChartRegionPicker: View {
        let library: ChartLibrary
        @State private var camera: MapCameraPosition
        @State private var visible: ChartBounds?
        @State private var chosen: ChartRegion?
        @Environment(\.dismiss) private var dismiss

        init(library: ChartLibrary) {
            self.library = library
            let start = library.charts.compactMap(\.bounds).first
            _camera = State(
                initialValue: start.map { .rect(VoyageChartView.mapRect($0)) }
                    ?? .region(
                        MKCoordinateRegion(
                            center: CLLocationCoordinate2D(latitude: 38, longitude: -100),
                            span: MKCoordinateSpan(latitudeDelta: 45, longitudeDelta: 70))))
        }

        private var inView: [ChartRegion] {
            guard let visible else { return [] }
            return library.regions.filter { $0.bounds.intersects(visible) }
        }

        var body: some View {
            VStack(spacing: 0) {
                map
                    .frame(height: 260)
                list
            }
            .navigationTitle("Download a Region")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task { await library.loadRegions() }
            .alert(
                "Download \(chosen?.title ?? "")?",
                isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } })
            ) {
                Button("Download") {
                    if let chosen { library.download(chosen) }
                    chosen = nil
                    dismiss()
                }
                .accessibilityIdentifier("charts.confirmDownload")
                Button("Cancel", role: .cancel) { chosen = nil }
            } message: {
                if let chosen { Text(Self.confirmation(chosen)) }
            }
        }

        static func confirmation(_ region: ChartRegion) -> String {
            let size = region.bytes.formatted(.byteCount(style: .file))
            let date = region.edition.formatted(date: .long, time: .omitted)
            return "\(size) from NOAA, made \(date). \(ChartsView.privacyText)"
        }

        private var map: some View {
            MapReader { proxy in
                Map(position: $camera) {
                    ForEach(library.regions) { region in
                        let installed = library.charts.contains { $0.id == region.id }
                        MapPolygon(coordinates: Self.corners(region.bounds))
                            .foregroundStyle((installed ? Color.green : Color.blue).opacity(0.12))
                            .stroke(installed ? Color.green : Color.blue, lineWidth: 1)
                    }
                }
                .mapStyle(.standard(pointsOfInterest: .excludingAll))
                .onMapCameraChange(frequency: .onEnd) { context in
                    let region = context.region
                    visible = ChartBounds(
                        west: max(-180, region.center.longitude - region.span.longitudeDelta / 2),
                        south: max(-90, region.center.latitude - region.span.latitudeDelta / 2),
                        east: min(180, region.center.longitude + region.span.longitudeDelta / 2),
                        north: min(90, region.center.latitude + region.span.latitudeDelta / 2))
                }
                .onTapGesture { point in
                    guard let coordinate = proxy.convert(point, from: .local) else { return }
                    chosen = library.regions
                        .filter { $0.bounds.contains(latitude: coordinate.latitude, longitude: coordinate.longitude) }
                        .min { area($0.bounds) < area($1.bounds) }
                }
                .accessibilityIdentifier("charts.regionMap")
            }
        }

        @ViewBuilder private var list: some View {
            ThemedList {
                switch library.catalogState {
                case .loading where library.regions.isEmpty, .idle:
                    ProgressView("Asking NOAA for its regions…")
                case .failed(let message) where library.regions.isEmpty:
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("charts.catalogError")
                    Button("Try Again") { Task { await library.loadRegions() } }
                default:
                    if !inView.isEmpty {
                        Section("On the Map") {
                            ForEach(inView) { regionRow($0) }
                        }
                    }
                    Section {
                        ForEach(library.regions) { regionRow($0) }
                    } header: {
                        Text("All Regions")
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("US waters only. \(ChartsView.privacyText)")
                            Link("NOAA ENC User Agreement", destination: NOAAChartCatalog.agreementURL)
                        }
                    }
                }
            }
        }

        private func regionRow(_ region: ChartRegion) -> some View {
            let installed = library.charts.first { $0.id == region.id }
            return Button {
                chosen = region
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(region.title)
                        .foregroundStyle(Color.primary)
                    Text(
                        [
                            region.edition.formatted(date: .abbreviated, time: .omitted),
                            region.bytes.formatted(.byteCount(style: .file)),
                            installed == nil ? nil : "On this iPhone",
                        ].compactMap { $0 }.joined(separator: " · ")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("charts.region.\(region.id)")
        }

        private func area(_ bounds: ChartBounds) -> Double {
            (bounds.north - bounds.south) * abs(bounds.east - bounds.west)
        }

        static func corners(_ bounds: ChartBounds) -> [CLLocationCoordinate2D] {
            [
                CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.west),
                CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.west),
                CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.east),
                CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.east),
            ]
        }
    }

    /// The charts on this iPhone, full screen, with their labels.
    struct ChartViewerView: View {
        let library: ChartLibrary
        @State private var visible: ChartBounds?

        private var shown: [InstalledChart] {
            visible.map(library.charts(in:)) ?? library.charts
        }

        var body: some View {
            VoyageChartView(
                library: library, initialBounds: Self.union(library.charts.compactMap(\.bounds)),
                onVisibleBoundsChange: { visible = $0 }
            )
            .ignoresSafeArea(edges: .bottom)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    NotForNavigationLabel(inset: 0, identifier: "chart.notForNavigation")
                    ChartLabels(charts: shown)
                }
                .padding(8)
            }
            .navigationTitle("Charts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
        }

        static func union(_ bounds: [ChartBounds]) -> ChartBounds? {
            guard var result = bounds.first else { return nil }
            for next in bounds.dropFirst() {
                result.west = min(result.west, next.west)
                result.east = max(result.east, next.east)
                result.south = min(result.south, next.south)
                result.north = max(result.north, next.north)
            }
            return result
        }
    }
#endif

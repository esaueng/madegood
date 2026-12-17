#if MADEGOOD_VOYAGES
    import SwiftUI
    import UniformTypeIdentifiers
    import WaterKit

    /// The route library: plan a new route, import one from GPX, open one in the planner.
    /// Routes are not for navigation.
    struct RoutesView: View {
        let library: RouteLibrary
        @State private var opened: UUID?
        @State private var importing = false
        @State private var deleting: Route?

        private var display: LiveDisplay { UserSettings.display(for: .sailing) }

        var body: some View {
            ThemedList {
                if let error = library.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("routes.error")
                }
                if !library.isAvailable {
                    Button("Retry Opening Routes", action: library.open)
                } else if library.routes.isEmpty {
                    ContentUnavailableView(
                        "No Routes", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                        description: Text("Plan a route on the map, or import one from a GPX file."))
                } else {
                    Section {
                        ForEach(library.routes) { route in
                            // A destination link: the Voyages stack's path holds voyage IDs only.
                            NavigationLink {
                                RoutePlannerView(id: route.id, library: library)
                            } label: {
                                row(route)
                            }
                            .accessibilityIdentifier("routes.route")
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) { deleting = route }
                            }
                        }
                    } footer: {
                        Text("Routes are not for navigation.")
                    }
                }
            }
            .navigationTitle("Routes")
            .task { library.open() }
            .navigationDestination(item: $opened) { id in
                RoutePlannerView(id: id, library: library)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Import GPX", systemImage: "square.and.arrow.down") { importing = true }
                        .disabled(!library.isAvailable)
                    Button("New Route", systemImage: "plus") {
                        if let route = library.createRoute() { opened = route.id }
                    }
                    .disabled(!library.isAvailable)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: Self.gpxTypes) { result in
                guard case .success(let url) = result else { return }
                let routes = library.importGPX(from: url)
                if routes.count == 1 { opened = routes[0].id }
            }
            .alert(
                "Delete “\(deleting?.name ?? "")”?",
                isPresented: Binding(
                    get: { deleting != nil }, set: { if !$0 { deleting = nil } })
            ) {
                Button("Delete Route", role: .destructive) {
                    if let deleting { library.delete(deleting.id) }
                    deleting = nil
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: {
                Text("Its waypoints are deleted too, unless another route uses them.")
            }
        }

        private func row(_ route: Route) -> some View {
            let waypoints = library.waypoints(of: route.id)
            return VStack(alignment: .leading) {
                Text(route.name)
                Text(summary(waypoints))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        private func summary(_ waypoints: [Waypoint]) -> String {
            let count = waypoints.count == 1 ? "1 waypoint" : "\(waypoints.count) waypoints"
            guard waypoints.count > 1 else { return count }
            return "\(count) · \(display.distance.display(RouteLeg.length(of: waypoints)).text)"
        }

        /// GPX files: the GPX type when the system knows one, and XML, which some apps use.
        static var gpxTypes: [UTType] {
            [UTType(filenameExtension: "gpx", conformingTo: .xml), .xml].compactMap { $0 }
        }
    }
#endif

#if MADEGOOD_VOYAGES
    import ActivityKit
    import SwiftUI
    import WidgetKit

    /// The next waypoint while following a route: its name, distance, bearing and ETA, and
    /// an alarm while one lasts. Not for navigation.
    struct VoyageLiveActivity: Widget {
        var body: some WidgetConfiguration {
            ActivityConfiguration(for: VoyageActivityAttributes.self) { context in
                VoyageLockScreenView(context: context)
                    .padding()
                    .activityBackgroundTint(Color.black.opacity(0.6))
                    .activitySystemActionForegroundColor(.white)
            } dynamicIsland: { context in
                DynamicIsland {
                    DynamicIslandExpandedRegion(.leading) {
                        Label(
                            context.attributes.routeName,
                            systemImage: "point.topleft.down.to.point.bottomright.curvepath"
                        )
                        .font(.caption)
                        .lineLimit(1)
                    }
                    DynamicIslandExpandedRegion(.trailing) {
                        Text("Not for navigation").font(.caption2).foregroundStyle(.secondary)
                    }
                    DynamicIslandExpandedRegion(.bottom) {
                        WaypointLine(state: context.state, isStale: context.isStale)
                    }
                } compactLeading: {
                    Image(
                        systemName: context.state.alarm == nil ? "mappin.and.ellipse" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(context.state.alarm == nil ? Color.white : Color.orange)
                } compactTrailing: {
                    Text(context.isStale || context.state.isFinished ? "–" : context.state.distance)
                        .monospacedDigit()
                        .font(.caption.weight(.semibold))
                } minimal: {
                    Image(systemName: "mappin.and.ellipse")
                }
            }
        }
    }

    private struct VoyageLockScreenView: View {
        let context: ActivityViewContext<VoyageActivityAttributes>

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(context.attributes.routeName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text("Not for navigation").font(.caption2).foregroundStyle(.secondary)
                }
                WaypointLine(state: context.state, isStale: context.isStale)
            }
            .foregroundStyle(.white)
        }
    }

    private struct WaypointLine: View {
        let state: VoyageActivityAttributes.ContentState
        /// Past the stale date: the app stopped updating, so no distance or bearing is shown.
        let isStale: Bool

        var body: some View {
            VStack(alignment: .leading, spacing: 2) {
                if state.isFinished {
                    Text("Route finished at \(state.waypoint)").font(.headline)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(state.waypoint.isEmpty ? "Next waypoint" : state.waypoint).font(.headline).lineLimit(1)
                        Spacer()
                        Text(isStale ? "Position not current" : "\(state.distance) · \(state.bearing)")
                            .font(.title3.weight(.bold).monospacedDigit())
                    }
                    if let alarm = state.alarm {
                        Label(alarm, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    } else if let eta = state.eta, !isStale {
                        Text("ETA \(eta, style: .time)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
#endif

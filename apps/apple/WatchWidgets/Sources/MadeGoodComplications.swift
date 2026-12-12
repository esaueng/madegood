import SwiftUI
import WidgetKit

/// Watch-face complications that open MadeGood (docs/PLAN.md §6 "Complication to start a
/// session"). They show the app's mark; tapping one launches the app at the sport list.
@main
struct MadeGoodComplications: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "app.madegood.launch", provider: Provider()) { _ in
            ComplicationView()
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("MadeGood")
        .description("Start a session.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

private struct Provider: TimelineProvider {
    struct Entry: TimelineEntry {
        var date: Date
    }

    func placeholder(in context: Context) -> Entry { Entry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        // Nothing changes over time, so one entry is enough.
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}

private struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryInline:
            Label("MadeGood", image: "logo.wave")
        case .accessoryRectangular:
            HStack(spacing: 6) {
                WaveMark().frame(width: 28, height: 28)
                VStack(alignment: .leading) {
                    Text("MadeGood").font(.headline)
                    Text("Start a session").font(.caption).foregroundStyle(.secondary)
                }
            }
        case .accessoryCorner:
            WaveMark()
                .padding(4)
                .widgetLabel("MadeGood")
        default:
            WaveMark().padding(6)
        }
    }
}

private struct WaveMark: View {
    var body: some View {
        Image("logo.wave")
            .resizable()
            .scaledToFit()
            .widgetAccentable()
            .accessibilityLabel("MadeGood")
    }
}

#if MADEGOOD_VOYAGES
    import Foundation
    import SwiftUI
    import WaterKit

    /// The instruments at a glance on the voyage screens (#128): wind, depth, boat speed,
    /// heading and water temperature, from readings no older than `InstrumentReadings.freshFor`.
    /// A reading that has gone quiet disappears rather than showing a value that may be wrong.
    struct InstrumentGlance: Equatable {
        struct Item: Equatable, Identifiable {
            let id: String
            let title: String
            let value: String
        }

        let items: [Item]

        /// `speed` formats m/s in the sailing unit the rest of the screen uses.
        init(_ readings: InstrumentReadings, at time: Date, speed: (Double) -> String) {
            func fresh(_ key: InstrumentReadings.Key) -> InstrumentReading? {
                readings.entries[key].flatMap { readings.isFresh($0, at: time) ? $0.reading : nil }
            }
            func value(_ key: InstrumentReadings.Key) -> Double? {
                switch fresh(key) {
                case .apparentWindAngle(let v)?, .apparentWindSpeed(let v)?, .trueWindAngle(let v)?,
                    .trueWindSpeed(let v)?, .windDirection(let v)?, .windSpeedOverGround(let v)?,
                    .speedThroughWater(let v)?, .headingTrue(let v)?, .headingMagnetic(let v)?,
                    .waterTemperature(let v)?:
                    return v
                case .depth(let v, _)?:
                    return v
                default:
                    return nil
                }
            }
            func joined(_ parts: String?...) -> String? { joined(parts) }
            func joined(_ parts: [String?]) -> String? {
                let present = parts.compactMap { $0 }
                return present.isEmpty ? nil : present.joined(separator: " · ")
            }

            var items: [Item] = []
            if let text = joined(
                value(.apparentWindAngle).map(InstrumentDisplay.relative), value(.apparentWindSpeed).map(speed))
            {
                items.append(Item(id: "apparentWind", title: "Apparent wind", value: text))
            }
            // True wind, else wind over ground; a complete pair wins over half of the other.
            let trueWind = [value(.trueWindAngle).map(InstrumentDisplay.relative), value(.trueWindSpeed).map(speed)]
            let overGround = [
                value(.windDirection).map { InstrumentDisplay.bearing($0) + "T" }, value(.windSpeedOverGround).map(speed),
            ]
            let useOverGround =
                (!overGround.contains(nil) && trueWind.contains(nil)) || trueWind.allSatisfy { $0 == nil }
            if let text = joined(useOverGround ? overGround : trueWind) {
                items.append(Item(id: "trueWind", title: useOverGround ? "Wind over ground" : "True wind", value: text))
            }
            // Below the keel is what a skipper watches; else the transducer, else the surface.
            for (reference, title) in [
                (InstrumentReading.DepthReference.keel, "Depth under keel"), (.transducer, "Depth"),
                (.surface, "Depth below surface"),
            ] {
                if let depth = value(.depth(reference)) {
                    items.append(
                        Item(id: "depth", title: title, value: InstrumentDisplay.number(depth, digits: 1) + " m"))
                    break
                }
            }
            if let boatSpeed = value(.speedThroughWater) {
                items.append(Item(id: "speedThroughWater", title: "Boat speed", value: speed(boatSpeed)))
            }
            if let heading = value(.headingTrue) {
                items.append(Item(id: "heading", title: "Heading", value: InstrumentDisplay.bearing(heading) + "T"))
            } else if let heading = value(.headingMagnetic) {
                items.append(Item(id: "heading", title: "Heading", value: InstrumentDisplay.bearing(heading) + "M"))
            }
            if let water = value(.waterTemperature) {
                items.append(
                    Item(id: "waterTemperature", title: "Water", value: InstrumentDisplay.number(water, digits: 1) + " °C"))
            }
            self.items = items
        }
    }

    /// The glance as two columns of tiles, for the route dashboard's panel.
    struct InstrumentTiles: View {
        let feed: InstrumentFeed
        let speed: (Double) -> String
        var secondary: Color = .secondary

        var body: some View {
            if feed.isEnabled {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let items = InstrumentGlance(feed.readings, at: InstrumentClock.now(), speed: speed).items
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Instruments").font(.caption.weight(.semibold)).foregroundStyle(secondary)
                            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                                ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { start in
                                    GridRow {
                                        tile(items[start])
                                        if start + 1 < items.count { tile(items[start + 1]) } else { Color.clear }
                                    }
                                }
                            }
                        }
                        // A container: the tiles keep their own identifiers.
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("instruments.glance")
                    }
                }
            }
        }

        private func tile(_ item: InstrumentGlance.Item) -> some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.caption).foregroundStyle(secondary)
                Text(item.value).font(.title3.weight(.semibold).monospacedDigit())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("instruments.glance.\(item.id)")
        }
    }

    /// The glance as list rows, for the active leg.
    struct InstrumentGlanceSection: View {
        let feed: InstrumentFeed
        let speed: (Double) -> String
        /// Ticks each second so readings that go quiet disappear. A timeline view around
        /// the section would make it one row.
        @State private var now = InstrumentClock.now()

        var body: some View {
            if feed.isEnabled {
                let items = InstrumentGlance(feed.readings, at: now, speed: speed).items
                Section("Instruments") {
                    if items.isEmpty {
                        Text("No recent readings").foregroundStyle(.secondary)
                            .accessibilityIdentifier("instruments.glance.none")
                    }
                    ForEach(items) { item in
                        LabeledContent(item.title) { Text(item.value).monospacedDigit() }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("instruments.glance.\(item.id)")
                    }
                }
                .task {
                    while !Task.isCancelled {
                        now = InstrumentClock.now()
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
        }
    }
#endif

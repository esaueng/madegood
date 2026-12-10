import Foundation
import WaterKit

extension PersonalRecordKind {
    /// The record's name on the records page and in the alert banner, as session detail
    /// names the same value.
    var title: String {
        switch self {
        case .longestTime: "Longest session"
        case .longestDistance: "Farthest session"
        case .paddle500m: "500 m"
        case .paddle1km: "1 km"
        case .paddle5km: "5 km"
        case .speed2s: "2 s"
        case .speed10s: "10 s"
        case .speed5x10s: "5 × 10 s"
        case .speed100m: "100 m"
        case .speed500m: "500 m"
        case .speedNauticalMile: "Nautical mile"
        case .speed1h: "1 hour"
        case .alpha500: "Alpha 500"
        case .upwindVMG: "Upwind VMG"
        }
    }

    /// The value in the sport's units: a time for paddling distances ("2:05") and the
    /// longest session ("1 h 23 min"), a distance or a speed otherwise.
    func valueText(_ value: Double, display: LiveDisplay) -> String {
        switch self {
        case .paddle500m, .paddle1km, .paddle5km: Formatting.elapsed(value.rounded())
        case .longestTime: Formatting.duration(value)
        case .longestDistance: display.distance(value)
        default: display.speed(value)
        }
    }
}

extension PersonalRecordAlert {
    /// The banner: "New personal best · 500 m", "New personal bests · 2 s, 10 s".
    var bannerText: String {
        let lead = kinds.count == 1 ? "New personal best" : "New personal bests"
        return "\(lead) · \(kinds.map(\.title).joined(separator: ", "))"
    }

    /// What VoiceOver reads for the banner, with the values.
    func accessibilityText(display: LiveDisplay) -> String {
        let records = kinds.compactMap { kind in values[kind].map { "\(kind.title), \(kind.valueText($0, display: display))" } }
        return ([kinds.count == 1 ? "New personal best" : "New personal bests"] + records).joined(separator: ". ")
    }
}

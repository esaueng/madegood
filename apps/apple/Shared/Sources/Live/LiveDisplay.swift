import Foundation
import WaterKit

/// Display units and text for live metrics. Values stay SI until here (AGENTS.md).
struct LiveDisplay {
    var speed: SpeedUnit
    var distance: DistanceUnit

    /// The automatic units: nautical on boats and boards, metric for paddling.
    static func standard(for sport: Sport) -> LiveDisplay {
        LiveDisplay(speed: .automatic(for: sport), distance: .automatic(for: sport))
    }

    func speed(_ metresPerSecond: Double?) -> String {
        guard let metresPerSecond else { return "–" }
        return speed.display(metresPerSecond).text
    }

    func distance(_ metres: Double) -> String {
        distance.display(metres).text
    }

    static func heartRate(_ bpm: Double?) -> String {
        guard let bpm else { return "–" }
        return "\(Int(bpm.rounded())) bpm"
    }

    /// Strokes per minute, whole numbers: "62 spm".
    static func strokeRate(_ strokesPerMinute: Double?) -> String {
        guard let strokesPerMinute else { return "–" }
        return "\(Int(strokesPerMinute.rounded())) spm"
    }

    static func strokeCount(_ count: Int?) -> String {
        guard let count else { return "–" }
        return "\(count)"
    }

    static func planing(_ planing: WindsurfAnalysis.Planing?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let planing else { return "–" }
        return "\(Formatting.elapsed(planing.time)) (\(planingShare(planing.fraction, locale: locale)))"
    }

    /// A share of time planing, 0–1, as a whole percentage in `locale` ("12%"; the format
    /// rounds half to even). The session debrief prints the share with this too.
    static func planingShare(_ fraction: Double, locale: Locale = .autoupdatingCurrent) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// Distance over strokes, in meters (feet with statute miles); blank before a stroke.
    func distancePerStroke(distance metres: Double, strokes: Int?) -> String {
        guard let strokes, strokes > 0, metres > 0 else { return "–" }
        return distance.shortLength(metres / Double(strokes)).text
    }

    static func course(_ degrees: Double?) -> String {
        guard let degrees else { return "–" }
        return "\(Int(degrees.rounded()) % 360)°"
    }

    /// "Lap 2" once the user has closed a lap; nil while still on the first.
    static func lapLabel(_ metrics: LiveMetrics?) -> String? {
        guard let metrics, !metrics.laps.isEmpty else { return nil }
        return "Lap \(metrics.currentLap.index)"
    }

    static func pauseLabel(_ state: LiveMetrics.PauseState) -> String? {
        switch state {
        case .moving: nil
        case .autoPaused: "Auto-paused"
        case .manuallyPaused: "Paused"
        }
    }
}

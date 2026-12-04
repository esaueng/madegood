import WaterKit

/// HealthKit follows manual pauses, keeping its live heart-rate source running through
/// automatic pauses. The route uses the final intervals for both kinds of pause.
struct WorkoutPause {
    private var manualPauseStart: Double?
    private var manualPauses: [Range<Double>] = []

    mutating func update(
        _ next: LiveMetrics.PauseState, at time: Double, pause: () -> Void, resume: () -> Void
    ) {
        if next == .manuallyPaused {
            guard manualPauseStart == nil else { return }
            manualPauseStart = time
            pause()
        } else if let start = manualPauseStart {
            manualPauses.append(start..<max(start, time))
            manualPauseStart = nil
            resume()
        }
    }

    func excludedIntervals(automatic: [ClosedRange<Double>]) -> [Range<Double>] {
        var pauses = manualPauses
        if let start = manualPauseStart { pauses.append(start..<Double.infinity) }
        pauses += automatic.map { $0.lowerBound..<$0.upperBound }
        var merged: [Range<Double>] = []
        for pause in pauses.sorted(by: { $0.lowerBound < $1.lowerBound }) where !pause.isEmpty {
            if let last = merged.last, pause.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, pause.upperBound)
            } else {
                merged.append(pause)
            }
        }
        return merged
    }
}

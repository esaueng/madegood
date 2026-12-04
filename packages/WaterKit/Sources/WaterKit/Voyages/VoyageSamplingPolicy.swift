/// How much location the phone asks Core Location for. The app maps each demand to a
/// Core Location configuration; see docs/voyage-recording.md for the expected rates.
public enum VoyageLocationDemand: String, Sendable, Hashable, CaseIterable {
    /// Full GPS at about 1 Hz, for an active leg or a suspected departure.
    case navigation
    /// Moored or anchored between legs: coarse accuracy and a distance filter, so the
    /// phone wakes only when the boat moves.
    case lowPower
}

/// Which fixes a Voyage leg keeps, and how hard the phone works for them. Every value is
/// SI (s, m, m/s, degrees). Speeds are Doppler speeds (`CLLocation.speed`), never
/// speeds derived from position differences. See docs/voyage-recording.md.
public struct VoyageSamplingPolicy: Sendable, Hashable {
    /// Keep one fix per this interval on a steady course, s.
    public var underwayInterval: Double = 8
    /// Keep one fix per this interval while turning or just after a stop, s.
    public var turningInterval: Double = 5
    /// A course change of at least this much since the last kept fix is a turn, degrees.
    public var turnAngle: Double = 20
    /// Under way, keep a fix early once the boat is clearly this far from the last kept
    /// fix (distance minus the fix's accuracy), m, so fast boats keep their shape (at
    /// 12.5 m/s, 8 s is already 100 m). It needs a Doppler speed of at least
    /// `movingAbove`, so position jitter alone never triggers it.
    public var maxSpacing: Double = 100
    /// Keep one fix per this interval while stopped during a leg, s.
    public var stoppedInterval: Double = 60
    /// Count as stopped below this Doppler speed, m/s…
    public var stoppedBelow: Double = 0.4
    /// …and as moving again at or above this one, m/s.
    public var movingAbove: Double = 0.8
    /// Silence in the incoming stream longer than this is a capture gap, s, unless
    /// Core Location reported that it paused because the phone is stationary.
    public var gapThreshold: Double = 30
    /// Low-power demand: requested horizontal accuracy, m.
    public var lowPowerAccuracy: Double = 100
    /// Low-power demand: deliver a fix only after the phone moves this far, m.
    public var lowPowerDistanceFilter: Double = 25

    public static let standard = VoyageSamplingPolicy()

    public init() {}

    /// Whether the boat counts as stopped, with hysteresis on Doppler speed. A missing
    /// speed counts as moving, which keeps the denser under-way cadence.
    public func isStopped(speed: Double?, wasStopped: Bool) -> Bool {
        guard let speed else { return false }
        return speed < (wasStopped ? movingAbove : stoppedBelow)
    }

    /// Whether a leg keeps `fix`, given the last kept fix and whether the boat is
    /// stopped now (from `isStopped`).
    public func keeps(_ fix: VoyagePosition, after lastKept: VoyagePosition, stopped: Bool) -> Bool {
        let elapsed = fix.timestamp - lastKept.timestamp
        if stopped { return elapsed >= stoppedInterval }
        if let speed = fix.speed, speed >= movingAbove,
            Geo.distance(lat1: lastKept.latitude, lon1: lastKept.longitude, lat2: fix.latitude, lon2: fix.longitude)
                - fix.horizontalAccuracy >= maxSpacing
        {
            return true
        }
        let turning =
            (lastKept.speed ?? movingAbove) < stoppedBelow || isTurning(from: lastKept.course, to: fix.course)
        return elapsed >= (turning ? turningInterval : underwayInterval)
    }

    private func isTurning(from previous: Double?, to current: Double?) -> Bool {
        guard let previous, let current else { return false }
        let difference = abs(current - previous)
        return min(difference, 360 - difference) >= turnAngle
    }
}

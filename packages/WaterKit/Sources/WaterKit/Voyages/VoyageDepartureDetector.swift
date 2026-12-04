/// Where a boat is moored or anchored: the running mean of its fixes while stopped.
public struct VoyageMooring: Codable, Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Detects departures and arrivals in a Voyage position stream. It uses hysteresis on
/// Doppler speed, distance from the mooring, and time, so GPS drift and a boat swinging
/// at anchor do not count as a departure. All values are SI. See
/// docs/voyage-recording.md, "Departure and arrival".
///
/// - Moored: low-power location. A fix at or above `underwayAbove`, or one clearly more
///   than `wakeRadius` from the mooring, wakes the detector into Departing.
/// - Departing: full GPS. The departure is confirmed once speed has stayed at or above
///   `underwayAbove` for `departureHold` and the boat is clearly `departureRadius` from
///   the mooring. It is dated back to the waking fix. Without confirmation within
///   `departureTimeout`, the detector goes back to Moored.
/// - Under way: a fix below `stoppedBelow` starts a stop. A fix at or above
///   `underwayAbove`, or one clearly outside `arrivalRadius` of where the stop began,
///   cancels it. A stop that lasts `arrivalHold` is an arrival, dated back to its start.
///
/// "Clearly" means the distance minus the fix's horizontal accuracy. A fix without a
/// Doppler speed counts only through its position. Silence longer than `maxSilence`
/// between fixes restarts the departure and arrival holds, because the boat may have
/// moved unseen. A reported stationary pause still restarts the departure run, but it
/// can complete an arrival.
public struct VoyageDepartureDetector: Sendable {
    public struct Config: Sendable, Hashable {
        /// Making way at or above this Doppler speed, m/s (about 1.9 kn)…
        public var underwayAbove: Double = 1.0
        /// …and stopped below this one, m/s (about 1 kn).
        public var stoppedBelow: Double = 0.5
        /// A moored fix this far from the mooring wakes full GPS, m.
        public var wakeRadius: Double = 75
        /// A departure needs the boat this far from the mooring, m…
        public var departureRadius: Double = 150
        /// …after this long at or above `underwayAbove`, s…
        public var departureHold: Double = 60
        /// …within this long of waking, s.
        public var departureTimeout: Double = 300
        /// An arrival needs the boat to stay within this distance of where it stopped, m…
        public var arrivalRadius: Double = 100
        /// …for this long, s.
        public var arrivalHold: Double = 600
        /// Silence between fixes longer than this restarts the holds, s.
        public var maxSilence: Double = 30

        public init() {}
    }

    public enum Phase: String, Sendable, Hashable {
        case moored, departing, underway, arriving
    }

    public enum Event: Equatable, Sendable {
        /// A confirmed departure, dated back to the fix that woke the detector.
        /// `positions` are the usable fixes from that one on, so a new leg can start
        /// with them.
        case departed(at: Double, positions: [VoyagePosition])
        /// A confirmed arrival, dated back to the first slow fix of the stop.
        case arrived(at: Double, mooring: VoyageMooring)
    }

    public let config: Config
    private var state: State
    private var lastTime: Double?

    /// Starts under way, for a boat already on passage.
    public static func underway(config: Config = Config()) -> Self {
        Self(config: config, state: .underway(nil))
    }

    /// Starts moored at `mooring`, or at the first fix when it is unknown, for a leg
    /// started at the dock or a boat waiting for its next departure.
    public static func moored(at mooring: VoyageMooring? = nil, config: Config = Config()) -> Self {
        Self(config: config, state: .moored(mooring.map(Mean.init)))
    }

    private init(config: Config, state: State) {
        self.config = config
        self.state = state
    }

    public var phase: Phase {
        switch state {
        case .moored: .moored
        case .departing: .departing
        case .underway(let stop): stop == nil ? .underway : .arriving
        }
    }

    /// The location the phone should ask for in the current phase.
    public var demand: VoyageLocationDemand { phase == .moored ? .lowPower : .navigation }

    /// The mooring while moored or departing, for the app to keep across relaunches.
    public var mooring: VoyageMooring? {
        switch state {
        case .moored(let mean): mean?.center
        case .departing(let departure): departure.mooring.center
        case .underway: nil
        }
    }

    /// Feeds one fix. Unusable fixes and fixes not newer than the last one are ignored.
    /// Pass `stationaryBefore` when Core Location reported the phone stationary for the
    /// whole silence before this fix, so a long pause can still complete an arrival.
    public mutating func ingest(_ fix: VoyagePosition, stationaryBefore: Bool = false) -> Event? {
        guard fix.isUsable, lastTime.map({ fix.timestamp > $0 }) ?? true else { return nil }
        let silent = lastTime.map { fix.timestamp - $0 > config.maxSilence } ?? false
        lastTime = fix.timestamp
        switch state {
        case .moored(let mean):
            state = moored(mean, fix)
            return nil
        case .departing(let departure):
            // A stationary phone is not making way, so a pause never counts towards the
            // departure run, reported or not.
            return departing(departure, fix, afterSilence: silent || stationaryBefore)
        case .underway(let stop):
            return underway(silent && !stationaryBefore ? nil : stop, fix)
        }
    }

    private func moored(_ mean: Mean?, _ fix: VoyagePosition) -> State {
        guard var mean else {
            // The first fix sets the mooring. It can still wake on speed.
            let mean = Mean(fix)
            return isFast(fix) ? .departing(Departure(mooring: mean, fix: fix, fast: true)) : .moored(mean)
        }
        if isFast(fix) || clearance(fix, from: mean.center) > config.wakeRadius {
            return .departing(Departure(mooring: mean, fix: fix, fast: isFast(fix)))
        }
        mean.add(fix)
        return .moored(mean)
    }

    private mutating func departing(_ departure: Departure, _ fix: VoyagePosition, afterSilence: Bool) -> Event? {
        if fix.timestamp - departure.since >= config.departureTimeout {
            let moved = clearance(fix, from: departure.mooring.center) > config.wakeRadius
            if isFast(fix) || (moved && fix.speed != nil && !isSlow(fix)) {
                // Making way, or away from the mooring and still moving below
                // `underwayAbove`: wake again from here, measured from the same mooring.
                state = .departing(Departure(mooring: departure.mooring, fix: fix, fast: isFast(fix)))
            } else if !moved {
                // A false alarm, such as a sheer at anchor.
                state = .moored(departure.mooring)
            } else {
                // The boat dragged or moved to a new spot and stopped there.
                state = .moored(Mean(fix))
            }
            return nil
        }
        var departure = departure
        departure.positions.append(fix)
        if afterSilence { departure.fastSince = nil }
        if isFast(fix) {
            departure.fastSince = departure.fastSince ?? fix.timestamp
        } else if isSlow(fix) {
            departure.fastSince = nil
        }
        if let fastSince = departure.fastSince, fix.timestamp - fastSince >= config.departureHold,
            clearance(fix, from: departure.mooring.center) >= config.departureRadius
        {
            state = .underway(nil)
            return .departed(at: departure.since, positions: departure.positions)
        }
        state = .departing(departure)
        return nil
    }

    private mutating func underway(_ stop: Stop?, _ fix: VoyagePosition) -> Event? {
        var stop = stop
        if isFast(fix) {
            stop = nil
        } else if var current = stop {
            if clearance(fix, from: current.start) > config.arrivalRadius {
                stop = isSlow(fix) ? Stop(fix) : nil
            } else {
                current.mean.add(fix)
                stop = current
            }
        } else if isSlow(fix) {
            stop = Stop(fix)
        }
        if let stop, fix.timestamp - stop.since >= config.arrivalHold {
            state = .moored(stop.mean)
            return .arrived(at: stop.since, mooring: stop.mean.center)
        }
        state = .underway(stop)
        return nil
    }

    private func isFast(_ fix: VoyagePosition) -> Bool { fix.speed.map { $0 >= config.underwayAbove } ?? false }
    private func isSlow(_ fix: VoyagePosition) -> Bool { fix.speed.map { $0 < config.stoppedBelow } ?? false }

    private func clearance(_ fix: VoyagePosition, from point: VoyageMooring) -> Double {
        Geo.distance(lat1: point.latitude, lon1: point.longitude, lat2: fix.latitude, lon2: fix.longitude)
            - fix.horizontalAccuracy
    }

    private enum State: Sendable {
        case moored(Mean?)
        case departing(Departure)
        case underway(Stop?)
    }

    private struct Departure: Sendable {
        let mooring: Mean
        let since: Double
        var fastSince: Double?
        var positions: [VoyagePosition]

        init(mooring: Mean, fix: VoyagePosition, fast: Bool) {
            self.mooring = mooring
            since = fix.timestamp
            fastSince = fast ? fix.timestamp : nil
            positions = [fix]
        }
    }

    private struct Stop: Sendable {
        let since: Double
        let start: VoyageMooring
        var mean: Mean

        init(_ fix: VoyagePosition) {
            since = fix.timestamp
            start = VoyageMooring(latitude: fix.latitude, longitude: fix.longitude)
            mean = Mean(fix)
        }
    }

    /// A running mean position, weighted by the inverse square of each fix's accuracy so
    /// coarse low-power fixes barely move it. Once it holds the weight of `cap` fixes at
    /// `typicalAccuracy` (an hour at 1 Hz), it forgets old fixes slowly. A boat that moves
    /// to a new spot gets a new mean when the departure check times out.
    private struct Mean: Sendable {
        static let cap = 3600.0
        static let typicalAccuracy = 5.0
        private(set) var center: VoyageMooring
        private var weight: Double

        init(_ center: VoyageMooring) {
            self.center = center
            weight = Self.weight(accuracy: Self.typicalAccuracy)
        }

        init(_ fix: VoyagePosition) {
            center = VoyageMooring(latitude: fix.latitude, longitude: fix.longitude)
            weight = Self.weight(accuracy: fix.horizontalAccuracy)
        }

        mutating func add(_ fix: VoyagePosition) {
            let added = Self.weight(accuracy: fix.horizontalAccuracy)
            let share = added / (weight + added)
            weight = min(weight + added, Self.cap * Self.weight(accuracy: Self.typicalAccuracy))
            center = VoyageMooring(
                latitude: center.latitude + (fix.latitude - center.latitude) * share,
                longitude: Self.wrap(center.longitude + Self.wrap(fix.longitude - center.longitude) * share))
        }

        private static func weight(accuracy: Double) -> Double {
            let accuracy = max(accuracy, 3)
            return 1 / (accuracy * accuracy)
        }

        /// Wraps a longitude or a longitude difference into -180..<180.
        private static func wrap(_ degrees: Double) -> Double {
            let shifted = (degrees + 180).truncatingRemainder(dividingBy: 360)
            return (shifted < 0 ? shifted + 360 : shifted) - 180
        }
    }
}

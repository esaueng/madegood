import Foundation

/// A voyage whose legs start and end by themselves (#216): the departure and arrival
/// detector, and what the app keeps of it across relaunches (`VoyageStore.autoLegs`). The
/// recorder feeds it every usable fix, including the ones a leg's sampling skips, and
/// carries out the actions it returns. See docs/voyage-recording.md, "Legs that start and
/// end by themselves".
///
/// - While moored between legs, the phone watches for a departure with low-power location
///   (`demand(legActive:)`). A departure starts a leg, dated back to the fix that woke
///   the detector, with the fixes since then.
/// - During a leg, an arrival ends it, dated back to where the boat stopped, and the
///   phone watches for the next departure from there.
/// - A leg started by hand starts moored, so loading the boat at the dock is not an
///   arrival: arrivals are only detected after a departure.
public struct VoyageAutoLegs: Sendable {
    /// What survives a relaunch.
    public struct State: Codable, Hashable, Sendable {
        /// The voyage whose legs start and end by themselves.
        public var voyageID: UUID
        /// Whether the boat has departed: under way, so an arrival is watched for. False
        /// while moored, between legs or in a leg started by hand that hasn't left yet.
        public var departed: Bool
        /// Where the boat lies while moored, once known.
        public var mooring: VoyageMooring?

        public init(voyageID: UUID, departed: Bool = false, mooring: VoyageMooring? = nil) {
            self.voyageID = voyageID
            self.departed = departed
            self.mooring = mooring
        }
    }

    public enum Action: Equatable, Sendable {
        /// Start a leg at `at` and record `positions` in it: no leg was active.
        case startLeg(at: Double, positions: [VoyagePosition])
        /// End the active leg at `at`, the first fix of the stop (`VoyageStore.endLeg(arrivedAt:)`).
        case endLeg(at: Double)
    }

    /// A saved mooring is written again once the detector's has moved this far from it, m,
    /// so a boat at anchor doesn't rewrite the state with every fix.
    public static let mooringSaveDistance = 10.0

    public private(set) var state: State
    /// The action returned last, until the caller has carried it out (`actionDone()`).
    /// Each fix until then returns it again, so a leg start or end that couldn't be saved
    /// is retried, while the detector goes on seeing the fixes: a pending start gains the
    /// usable ones, and is dropped if the boat stops again before it is done; a pending
    /// end is dropped if the boat departs again first, and the leg goes on. Not saved: a
    /// relaunch resumes from `state`.
    public private(set) var pending: Action?
    private var detector: VoyageDepartureDetector

    /// Resumes from `state`: under way when it had departed, otherwise moored at its
    /// mooring (or at the first fix). A departure that was being checked starts over.
    public init(_ state: State, config: VoyageDepartureDetector.Config = .init()) {
        self.state = state
        detector = state.departed ? .underway(config: config) : .moored(at: state.mooring, config: config)
    }

    public var phase: VoyageDepartureDetector.Phase { detector.phase }

    /// The location the phone should ask for: full GPS while a leg records, otherwise the
    /// detector's (low power while moored, full GPS while a departure is checked).
    public func demand(legActive: Bool) -> VoyageLocationDemand { legActive ? .navigation : detector.demand }

    /// Feeds one fix (see `VoyageDepartureDetector.ingest`). Returns what to do (the
    /// pending action, while there is one), and whether `state` changed and should be
    /// saved once the action is done. A pending action is dropped once a leg was started
    /// or ended by hand.
    public mutating func ingest(
        _ fix: VoyagePosition, stationaryBefore: Bool = false, legActive: Bool
    ) -> (action: Action?, stateChanged: Bool) {
        switch pending {
        case .startLeg where legActive, .endLeg where !legActive: pending = nil
        default: break
        }
        var next = state
        var action: Action?
        let event = detector.ingest(fix, stationaryBefore: stationaryBefore)
        switch event {
        case .departed(let at, let positions):
            next.departed = true
            next.mooring = nil
            if !legActive { action = .startLeg(at: at, positions: positions) }
        case .arrived(let at, let mooring):
            next.departed = false
            next.mooring = mooring
            if legActive { action = .endLeg(at: at) }
        case nil:
            if let current = detector.mooring,
                next.mooring.map({ Self.distance($0, current) >= Self.mooringSaveDistance }) ?? true
            {
                next.mooring = current
            }
        }
        let changed = next != state
        state = next
        switch (pending, event) {
        case (nil, _):
            pending = action
        case (.startLeg(let at, var positions), nil):
            // Still under way: the leg, once started, records this fix too.
            if fix.isUsable, positions.last.map({ fix.timestamp > $0.timestamp }) ?? true {
                positions.append(fix)
                pending = .startLeg(at: at, positions: positions)
            }
        case (.startLeg, .arrived), (.endLeg, .departed):
            // Stopped again before the leg could start, or left again before it could end.
            pending = nil
        case (.startLeg, .departed), (.endLeg, _):
            break
        }
        return (pending, changed)
    }

    /// The pending action was carried out.
    public mutating func actionDone() { pending = nil }

    private static func distance(_ a: VoyageMooring, _ b: VoyageMooring) -> Double {
        Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }
}

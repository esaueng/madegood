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
    /// Each fix until then returns it again: a leg start or end that couldn't be saved is
    /// retried, never lost to what the detector sees next. Not saved: a relaunch resumes
    /// from `state`.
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

    /// Feeds one fix (see `VoyageDepartureDetector.ingest`). Returns what to do, and
    /// whether `state` changed and should be saved once the action is done. While an
    /// action is pending, returns it again without feeding the fix, unless a leg was
    /// started or ended by hand in the meantime.
    public mutating func ingest(
        _ fix: VoyagePosition, stationaryBefore: Bool = false, legActive: Bool
    ) -> (action: Action?, stateChanged: Bool) {
        switch pending {
        case .startLeg where !legActive, .endLeg where legActive:
            return (pending, false)
        default:
            pending = nil
        }
        var next = state
        var action: Action?
        switch detector.ingest(fix, stationaryBefore: stationaryBefore) {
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
        pending = action
        return (action, changed)
    }

    /// The pending action was carried out.
    public mutating func actionDone() { pending = nil }

    private static func distance(_ a: VoyageMooring, _ b: VoyageMooring) -> Double {
        Geo.distance(lat1: a.latitude, lon1: a.longitude, lat2: b.latitude, lon2: b.longitude)
    }
}

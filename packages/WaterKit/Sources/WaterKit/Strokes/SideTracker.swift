import Foundation

/// The paddling side of each canoe or SUP cycle, from the cycle's mean gravity direction in
/// the device frame (docs/metrics.md "Sides"). Side 0 is the side paddled first: the watch
/// cannot tell left from right.
///
/// It remembers the orientations it has seen paddled, each with its side, and a cycle takes
/// the side of the nearest one. Only an orientation further than `switchAngle` from every
/// remembered one is new, and a new one is on the other side from the orientation paddled
/// most. Toggling the side at every switch instead made the labels depend on every earlier
/// decision: one marginal switch (a cycle 40.0° from the reference at one sample rate and
/// 39.9° at another) swapped every label after it. A new orientation's side does not depend on
/// the side paddled just before it either (the review of this change found that a marginal
/// stretch then put the next real switch on the wrong side for good), and an orientation
/// paddled only briefly is forgotten once `briefCycles` pass without it, so a marginal one
/// stops pulling later paddling nearby to its side. A marginal decision mostly changes the
/// labels of the stretch it concerns, and paddling in an orientation seen before gets that
/// orientation's side again. Not fully: paddling back near a marginal orientation before it
/// is forgotten still takes its side, and with three or more orientations far apart the
/// orientation paddled most can depend on a marginal stretch (docs/metrics.md "Sides").
struct SideTracker: Sendable {
    struct Orientation: Sendable, Hashable {
        /// Unit gravity direction in the device frame.
        var direction: Vector3
        var side: Int
        /// The cycle that last took or confirmed this orientation, for forgetting the oldest.
        var lastUsed: Int
        /// Cycles paddled on it.
        var cycles: Int
    }

    let switchAngle: Double
    let agreementAngle: Double
    let switchCycles: Int
    let memory: Int
    let trackingWeight: Double
    let briefCycles: Int

    /// The side of the latest cycle.
    private(set) var side = 0
    /// Confirmed switches.
    private(set) var switches = 0
    private(set) var orientations: [Orientation] = []
    /// Cycles that may start a switch, oldest first, with the caller's tags.
    private var candidates: [(gravity: Vector3, tag: Int?)] = []
    private var cyclesSeen = 0

    init(config: StrokeDetector.Config) {
        switchAngle = config.sideSwitchAngle
        agreementAngle = config.sideAgreementAngle
        switchCycles = max(1, config.sideSwitchCycles)
        memory = max(2, config.sideOrientations)
        trackingWeight = config.sideTrackingWeight
        briefCycles = max(0, config.sideBriefOrientationCycles)
    }

    /// Adds a cycle's mean gravity direction (a unit vector, nil when unknown); the cycle is on
    /// `side` as it stood before the call. When this confirms a switch, returns the tags of
    /// the cycles that started it (this one included), which move to the new `side`.
    mutating func add(_ gravity: Vector3?, tag: Int?) -> [Int] {
        cyclesSeen += 1
        forgetBriefOrientations()
        guard let gravity else {
            // Unknown: the candidates are no longer in a row.
            candidates.removeAll()
            return []
        }
        guard let nearest = nearest(to: gravity) else {
            orientations = [Orientation(direction: gravity, side: 0, lastUsed: cyclesSeen, cycles: 1)]
            return []
        }
        let distance = StrokeDetector.angle(gravity, orientations[nearest].direction)
        if orientations[nearest].side == side, distance <= switchAngle {
            // Paddling on as before.
            candidates.removeAll()
            track(nearest, toward: gravity, distance: distance)
            return []
        }
        // Nearer an orientation of the other side, or further than `switchAngle` from every
        // one: the cycle may start a switch.
        candidates.append((gravity, tag))
        guard candidates.count >= switchCycles else { return [] }
        let sum = candidates.reduce(Vector3.zero) {
            Vector3(x: $0.x + $1.gravity.x, y: $0.y + $1.gravity.y, z: $0.z + $1.gravity.z)
        }
        guard let mean = StrokeDetector.normalized(sum),
            candidates.allSatisfy({ StrokeDetector.angle($0.gravity, mean) <= agreementAngle })
        else {
            candidates.removeFirst()
            return []
        }
        let known = self.nearest(to: mean) ?? nearest
        let knownDistance = StrokeDetector.angle(mean, orientations[known].direction)
        let target: Int
        if knownDistance <= switchAngle {
            // An orientation paddled before: its side.
            target = orientations[known].side
            track(known, toward: mean, distance: knownDistance, cycles: candidates.count)
        } else {
            // A new orientation: on the other side from the one paddled most, which a marginal
            // stretch of a few cycles cannot be. The one used longest ago is forgotten beyond
            // `memory`.
            let most = orientations.indices.max { orientations[$0].cycles < orientations[$1].cycles } ?? nearest
            target = 1 - orientations[most].side
            orientations.append(
                Orientation(direction: mean, side: target, lastUsed: cyclesSeen, cycles: candidates.count))
            if orientations.count > memory,
                let oldest = orientations.indices.min(by: { orientations[$0].lastUsed < orientations[$1].lastUsed })
            {
                orientations.remove(at: oldest)
            }
        }
        let tags = candidates.compactMap(\.tag)
        candidates.removeAll()
        guard target != side else { return [] }
        side = target
        switches += 1
        return tags
    }

    /// Forgets orientations on the other side paddled for fewer than `briefCycles` cycles and
    /// not used for as many: a marginal stretch taken as a switch at one sample rate and not
    /// at another would otherwise keep pulling later paddling near it to its side.
    private mutating func forgetBriefOrientations() {
        orientations.removeAll {
            $0.side != side && $0.cycles < briefCycles && cyclesSeen - $0.lastUsed > briefCycles
        }
    }

    private func nearest(to gravity: Vector3) -> Int? {
        orientations.indices.min {
            StrokeDetector.angle(gravity, orientations[$0].direction)
                < StrokeDetector.angle(gravity, orientations[$1].direction)
        }
    }

    /// Moves an orientation toward a cycle on it, the more the nearer the cycle: a cycle close
    /// to `switchAngle` barely moves it, so whether such a cycle counts as the same orientation
    /// (which can differ between sample rates) changes little after it.
    private mutating func track(_ index: Int, toward gravity: Vector3, distance: Double, cycles: Int = 1) {
        let weight = trackingWeight * max(0, 1 - distance / switchAngle)
        let old = orientations[index].direction
        orientations[index].direction =
            StrokeDetector.normalized(
                Vector3(
                    x: old.x + (gravity.x - old.x) * weight, y: old.y + (gravity.y - old.y) * weight,
                    z: old.z + (gravity.z - old.z) * weight)) ?? old
        orientations[index].lastUsed = cyclesSeen
        orientations[index].cycles += cycles
    }
}

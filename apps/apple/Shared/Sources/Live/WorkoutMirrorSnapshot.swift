import Foundation
import WaterKit

/// The readings shared by the phone's local and mirrored live screens. Units are SI.
struct LiveReadings: Codable, Equatable, Sendable {
    var elapsed: Double
    var movingTime: Double
    var distance: Double
    /// Moving time under way (motorboat engine time), s. Nil from older watch builds.
    var underWayTime: Double?
    /// Moving time with no trusted Doppler speed, s (charged at the higher of the two fuel
    /// rates). Nil from older watch builds.
    var noSpeedTime: Double?
    var speed: Double?
    var averageSpeed: Double?
    var maxSpeed10s: Double?
    var course: Double?
    var heartRate: Double?
    var pauseState: LiveMetrics.PauseState
    var lap: Int?
    /// Paddle strokes (kayak, canoe, SUP); absent from older watches' snapshots.
    var strokeRate: Double?
    var strokeCount: Int?
    /// Paddling target zones; nil from older watch apps and when no target is set.
    var strokeRateTarget: TargetZone?
    var speedTarget: TargetZone?
    /// Windsurfing only. Optional, so snapshots from an older watch app still decode.
    var speedCategories: SpeedCategoryReadings?
    /// Sailing only: wind estimate, VMG and maneuvers. Optional for older watch apps.
    var sailing: SailingReadings?
    /// Bearing, distance and time back to launch while the fix is fresh. Optional for older
    /// watch apps.
    var backToLaunch: BackToLaunchReadings?
    /// How many times the turnaround alert has fired this session; nil when it is off, and
    /// from older watch apps. A count, not a flag, so the phone shows each alert once.
    var turnaroundAlerts: Int?
    /// The user tapped "Heading back" on the turnaround alert: no more alerts this session.
    /// Nil when the alert is off, and from older watch apps.
    var turnaroundHeadedBack: Bool?
    /// Sailing: distance, bearing, VMG and time to the pinged windward mark, and the
    /// laylines, while the fix is fresh. Optional for older watch apps; older phone apps
    /// ignore it.
    var windwardMark: WindwardMarkReadings?

    init(
        _ metrics: LiveMetrics?, strokes: StrokeDetector.Metrics? = nil, targets: LiveTargets.Zones? = nil,
        backToLaunch: BackToLaunchReadings? = nil, turnaroundAlerts: Int? = nil, turnaroundHeadedBack: Bool? = nil,
        windwardMark: WindwardMarkReadings? = nil
    ) {
        elapsed = metrics?.elapsed ?? 0
        movingTime = metrics?.movingTime ?? 0
        distance = metrics?.distance ?? 0
        underWayTime = metrics?.underWayTime
        noSpeedTime = metrics?.noSpeedTime
        speed = metrics?.speed
        averageSpeed = metrics?.averageSpeed
        maxSpeed10s = metrics?.maxSpeed10s
        course = metrics?.course
        heartRate = metrics?.heartRate
        pauseState = metrics?.pauseState ?? .moving
        lap = metrics.flatMap { $0.laps.isEmpty ? nil : $0.currentLap.index }
        strokeRate = strokes?.strokeRate
        strokeCount = strokes?.strokeCount
        strokeRateTarget = targets?.strokeRate
        speedTarget = targets?.speed
        speedCategories = metrics?.speedCategories.map(SpeedCategoryReadings.init)
        sailing = metrics?.sailing.map(SailingReadings.init)
        self.backToLaunch = backToLaunch
        self.turnaroundAlerts = turnaroundAlerts
        self.turnaroundHeadedBack = turnaroundHeadedBack
        self.windwardMark = windwardMark
    }
}

extension LiveReadings {
    /// What the watch mirrors when it sends a snapshot: the latest metrics, and back to launch
    /// with the fix's age at `sessionTime`, the session clock read when `sentAt` is stamped.
    /// Not the readings from the last screen update: the mirror sends on its own schedule, so
    /// a fix 9.8 s old at that update can be 10.7 s old when sent. The windward mark is aged
    /// the same way, and sent without its laylines (`WindwardMarkReadings.withoutLaylines`).
    static func mirrored(
        _ metrics: LiveMetrics?, strokes: StrokeDetector.Metrics?, targets: LiveTargets.Zones?,
        returnToLaunch: ReturnToLaunch?, turnaround: TurnaroundAlert? = nil, turnaroundAlerts: Int? = nil,
        windwardMark: WindwardMarkTracker? = nil, sessionTime: Double
    ) -> LiveReadings {
        LiveReadings(
            metrics, strokes: strokes, targets: targets,
            backToLaunch: BackToLaunchReadings(returnToLaunch, at: sessionTime, turnaround: turnaround),
            turnaroundAlerts: turnaroundAlerts, turnaroundHeadedBack: turnaround.map { $0.headedBackAt != nil },
            windwardMark: WindwardMarkReadings(windwardMark, at: sessionTime)?.withoutLaylines())
    }
}

/// A message from the mirroring iPhone to the watch, sent over the mirrored workout session
/// the snapshots arrive on. The watch acts on it only for the session it is recording, and
/// ignores a kind it does not know (it fails to decode).
struct WorkoutMirrorCommand: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// "Heading back" on the turnaround alert.
        case turnaroundHeadingBack
    }

    let sessionID: UUID
    let kind: Kind
}

/// An ephemeral HealthKit message. Full snapshots make coalescing and reconnect safe.
struct WorkoutMirrorSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version = Self.currentVersion
    /// The watch's recording UUID, also used in the finished file.
    let sessionID: UUID
    /// Increases for the entire recording, including across connection changes.
    let sequence: UInt64
    let sport: Sport
    let sentAt: Date
    let readings: LiveReadings
    // Man-overboard fields: optional and outside the version, so older apps on either
    // side decode the rest and keep MOB working with what they know.

    /// The watch's guidance target, the one field builds before the list read.
    var manOverboard: ManOverboard.Mark? = nil
    /// All of the watch's marks with their IDs, empty when none is set.
    var manOverboardMarks: [ManOverboard.Mark]? = nil
    /// IDs of marks the watch cleared. Only these clear the phone's copy: a mark merely
    /// missing from `manOverboardMarks` is never treated as cleared.
    var manOverboardCleared: [UUID]? = nil

    /// When this phone accepted the snapshot from the watch, on its monotonic clock (which
    /// keeps counting while the phone sleeps and ignores wall-clock changes). Set by the
    /// receiver, local only: never encoded, so the wire format is unchanged.
    var receivedAt: ContinuousClock.Instant? = nil
    /// How long the snapshot was in transit, s: the phone's wall clock at acceptance less
    /// `sentAt`, never below 0. Read once, so a later wall-clock change cannot move the
    /// snapshot's age. Set by the receiver with `receivedAt`, local only, never encoded.
    var transit: TimeInterval? = nil

    private enum CodingKeys: String, CodingKey {
        case version, sessionID, sequence, sport, sentAt, readings, manOverboard, manOverboardMarks,
            manOverboardCleared
    }

    /// The watch's marks, from whichever field the sender wrote; nil from a watch app
    /// that sends neither.
    var watchMarks: [ManOverboard.Mark]? {
        manOverboardMarks ?? manOverboard.map { [$0] }
    }

    func age(at date: Date) -> TimeInterval {
        max(0, date.timeIntervalSince(sentAt))
    }
}

/// Per-sport defaults for the live session engine. The app can override any field
/// from the user's settings; these are the starting values.
public struct SportProfile: Sendable, Hashable {
    public var sport: Sport
    public var autoPause: AutoPause.Config
    /// Close a lap automatically every this many metres; nil for manual laps only.
    public var autoLapDistance: Double?
    /// Whether the session is saved to Apple Health as a workout by default.
    public var savesWorkoutByDefault: Bool
    /// Whether the engine tracks the speedsurfing categories (docs/metrics.md).
    public var tracksSpeedCategories: Bool
    /// Whether the engine estimates wind and counts tacks and gybes (docs/metrics.md).
    public var tracksSailing: Bool
    /// Windsurfing planing threshold, m/s.
    public var planingSpeedThreshold: Double
    /// Vehicle detection (docs/metrics.md "Transport"); nil turns it off.
    public var transport: Transport.Config?

    public init(
        sport: Sport, autoPause: AutoPause.Config, autoLapDistance: Double? = nil, savesWorkoutByDefault: Bool = true,
        tracksSpeedCategories: Bool? = nil, tracksSailing: Bool? = nil,
        planingSpeedThreshold: Double = SportSettings.defaultPlaningSpeedThreshold, transport: Transport.Config? = nil
    ) {
        self.sport = sport
        self.autoPause = autoPause
        self.autoLapDistance = autoLapDistance
        self.savesWorkoutByDefault = savesWorkoutByDefault
        self.tracksSpeedCategories = tracksSpeedCategories ?? (sport == .windsurfing)
        self.tracksSailing = tracksSailing ?? (sport == .sailing)
        self.planingSpeedThreshold = planingSpeedThreshold
        self.transport = transport
    }

    /// User-configurable analysis inputs captured when a recording starts.
    public struct RecordingSettings: Sendable, Hashable, Codable {
        public let autoPause: Bool
        public let planingSpeedThreshold: Double

        public init(profile: SportProfile) {
            autoPause = profile.autoPause.enabled
            planingSpeedThreshold = profile.planingSpeedThreshold
        }
    }

    public static func recorded(for sport: Sport, settings: RecordingSettings?) -> SportProfile {
        var profile = standard(for: sport)
        if let settings {
            profile.autoPause.enabled = settings.autoPause
            profile.planingSpeedThreshold = settings.planingSpeedThreshold
        }
        return profile
    }

    /// Defaults from docs/PLAN.md §5: auto-pause is on for paddling and off for sailing,
    /// windsurfing and motorboating, where drifting or waiting for wind is part of the
    /// session. Motorboat trips are not Health workouts unless the user opts in. Paddle
    /// sports leave out vehicle legs (`Transport`), whatever the auto-pause setting.
    public static func standard(for sport: Sport) -> SportProfile {
        switch sport {
        case .kayak, .canoe, .sup:
            SportProfile(sport: sport, autoPause: AutoPause.Config(enabled: true), transport: Transport.Config())
        case .sailing, .windsurfing:
            SportProfile(sport: sport, autoPause: AutoPause.Config(enabled: false))
        case .motorboating:
            SportProfile(sport: sport, autoPause: AutoPause.Config(enabled: false), savesWorkoutByDefault: false)
        }
    }
}

#if MADEGOOD_VOYAGES
    import Foundation
    import WaterKit

    /// How the route dashboard shows bearings and the chart, and which alarms sound (iPhone,
    /// this device only). Stored as JSON in user defaults; a value it can't read is the
    /// default.
    struct RouteFollowSettings: Codable, Equatable {
        enum Reference: String, Codable, CaseIterable {
            case trueNorth = "true"
            case magnetic
        }

        enum Orientation: String, Codable, CaseIterable {
            case northUp
            case courseUp
        }

        var reference = Reference.trueNorth
        var orientation = Orientation.northUp
        /// Red on black for the dashboard's chrome, for the eyes at night.
        var nightPalette = false
        /// Off course, arrival and lost GPS, with the off-course limit.
        var alarms = RouteAlarms.Config()
        /// Speak each alarm (through `CueSpeaker`) as well as the haptic.
        var speakAlarms = false

        static let key = "routes.followSettings"

        static func load(from defaults: UserDefaults = .standard) -> RouteFollowSettings {
            guard let data = defaults.data(forKey: key),
                let settings = try? JSONDecoder().decode(RouteFollowSettings.self, from: data)
            else { return RouteFollowSettings() }
            return settings
        }

        func save(to defaults: UserDefaults = .standard) {
            if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
        }

        /// Fields added later decode to their defaults.
        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = RouteFollowSettings()
            reference = (try? container.decode(Reference.self, forKey: .reference)) ?? defaults.reference
            orientation = (try? container.decode(Orientation.self, forKey: .orientation)) ?? defaults.orientation
            nightPalette = (try? container.decode(Bool.self, forKey: .nightPalette)) ?? defaults.nightPalette
            alarms = (try? container.decode(RouteAlarms.Config.self, forKey: .alarms)) ?? defaults.alarms
            speakAlarms = (try? container.decode(Bool.self, forKey: .speakAlarms)) ?? defaults.speakAlarms
        }
    }

    /// Bearings for display: whole degrees, true or magnetic by setting.
    enum RouteBearing {
        struct Shown: Equatable {
            var text: String
            /// False when magnetic was asked for but the model has no answer here or the
            /// compass is unreliable (blackout zone): the bearing is true.
            var isMagnetic: Bool
            /// Magnetic, in the WMM's caution zone: the compass can be unreliable.
            var isCaution = false
        }

        /// "045°T", or "041°M" with the declination at the boat's `latitude`, `longitude` on
        /// `date` (docs/metrics.md, "Magnetic bearings").
        static func text(
            _ trueBearing: Double, reference: RouteFollowSettings.Reference, latitude: Double, longitude: Double,
            date: Date
        ) -> Shown {
            if reference == .magnetic,
                let declination = MagneticDeclination.declination(latitude: latitude, longitude: longitude, date: date),
                declination.zone != .blackout
            {
                let magnetic = MagneticDeclination.magnetic(fromTrue: trueBearing, declination: declination.degrees)
                return Shown(
                    text: String(format: "%03d°M", whole(magnetic)), isMagnetic: true,
                    isCaution: declination.zone == .caution)
            }
            return Shown(text: String(format: "%03d°T", whole(trueBearing)), isMagnetic: false)
        }

        private static func whole(_ degrees: Double) -> Int {
            let value = Int(degrees.rounded()) % 360
            return value < 0 ? value + 360 : value
        }
    }
#endif

import Foundation

/// Whether Apple's on-device model (Foundation Models) can run on this iPhone now. Shared by
/// the on-device features (docs/on-device-ai.md): each is hidden, setting and all, unless
/// this is `available`.
enum OnDeviceModelAvailability: Equatable, Sendable {
    case available
    case unavailable(Reason)

    enum Reason: Equatable, Sendable {
        case deviceNotEligible
        case appleIntelligenceNotEnabled
        case modelNotReady
        case unsupportedLocale
        case unknown
    }

    var isAvailable: Bool { self == .available }
}

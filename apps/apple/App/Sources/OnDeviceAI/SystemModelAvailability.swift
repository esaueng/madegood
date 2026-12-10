import Foundation
import FoundationModels

extension OnDeviceModelAvailability {
    /// The on-device system model's availability now. Only `SystemLanguageModel`: never
    /// Private Cloud Compute or another server model.
    @MainActor static var system: OnDeviceModelAvailability {
        let model = SystemLanguageModel.default
        return OnDeviceModelAvailability(model.availability, supportsLocale: model.supportsLocale())
    }

    /// The system's answer plus the language check: the system says `available` even when
    /// the device's language is one the model doesn't support.
    init(_ system: SystemLanguageModel.Availability, supportsLocale: Bool) {
        switch system {
        case .available: self = supportsLocale ? .available : .unavailable(.unsupportedLocale)
        case .unavailable(.deviceNotEligible): self = .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled): self = .unavailable(.appleIntelligenceNotEnabled)
        case .unavailable(.modelNotReady): self = .unavailable(.modelNotReady)
        case .unavailable: self = .unavailable(.unknown)
        }
    }
}

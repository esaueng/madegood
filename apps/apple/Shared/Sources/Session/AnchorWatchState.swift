import Foundation

/// Whether an anchor watch is armed on the iPhone, for the new record alert on both devices
/// (docs/metrics.md "New record alert"). The anchor alarm is the iPhone's (AlarmKit), and the
/// watch cannot hear it come due in time: WatchConnectivity may deliver a message seconds or
/// minutes late. Arming comes well before any alarm can sound, so the armed state reaches the
/// watch in time through the application context (the settings path), and both devices treat
/// an armed anchor watch, sounding or not, as owning the user's attention.
@MainActor
final class AnchorWatchState {
    static let shared = AnchorWatchState()

    /// The application context key (docs/formats.md): `true` while armed. An iPhone app
    /// that predates it never sends it, and a context without it reads as not armed.
    nonisolated static let contextKey = "anchorWatchArmed"

    /// The iPhone's anchor watch, installed at launch on the iPhone (`AnchorWatch`).
    var localArmed: () -> Bool = { false }
    /// The latest state the iPhone sent, on the watch.
    private(set) var phoneArmed = false
    private let readsPhone: Bool

    init(readsPhone: Bool = AnchorWatchState.isWatch) {
        self.readsPhone = readsPhone
    }

    nonisolated static var isWatch: Bool {
        #if os(watchOS)
            true
        #else
            false
        #endif
    }

    /// Whether an anchor watch is armed: the iPhone's own, or on the watch the iPhone's
    /// latest word.
    var isArmed: Bool { readsPhone ? phoneArmed : localArmed() }

    /// Takes the state from the iPhone's application context.
    func receive(context: [String: Any]) {
        phoneArmed = context[Self.contextKey] as? Bool ?? false
    }
}

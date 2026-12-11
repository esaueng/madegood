import Foundation

/// The safety events that fire on this device, counted the moment each fires and passed at
/// once to every recorder listening, so a recording's safety latch
/// (`SessionRecorder.safetyLatched`) sets the moment one fires, and still sees one that came
/// and went between two fixes or ticks: a man-overboard press (marked, waiting for a fix, or
/// refused at the mark limit), a watch mark the iPhone adopts or refuses, a "Turn back" from
/// the turnaround alert, and on the iPhone arming the anchor watch and every anchor alarm
/// (drift or GPS loss) coming due, scheduled, sounding or stopped. docs/metrics.md "New
/// record alert".
@MainActor
enum SafetyEvents {
    /// Listens for safety events as they fire.
    protocol Listener: AnyObject {
        @MainActor func safetyEventFired()
    }

    private final class Weak {
        weak var listener: (any Listener)?
        init(_ listener: any Listener) { self.listener = listener }
    }

    /// How many have fired on this device since launch. Only ever grows.
    private(set) static var count = 0
    private static var listeners: [Weak] = []

    /// This device's anchor watch, armed or with an alarm due or sounding now: installed at
    /// launch on the iPhone (`AnchorWatch.silencesRecordAlerts`). The watch has no anchor
    /// watch.
    static var isAnchorActive: @MainActor () -> Bool = { false }

    static func fire() {
        count &+= 1
        listeners.removeAll { $0.listener == nil }
        for entry in listeners { entry.listener?.safetyEventFired() }
    }

    /// `listener` hears every event that fires from now on, until it is deallocated.
    static func listen(_ listener: any Listener) {
        guard !listeners.contains(where: { $0.listener === listener }) else { return }
        listeners.append(Weak(listener))
    }
}

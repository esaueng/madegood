import Foundation

/// The safety events that fire on this device, counted the moment each fires, so a
/// recording's safety latch (`SessionRecorder.safetyLatched`) sees one that came and went
/// between two fixes or ticks: a man-overboard press (marked, waiting for a fix, or refused
/// at the mark limit), a watch mark the iPhone adopts or refuses, a "Turn back" from the
/// turnaround alert, and on the iPhone an anchor alarm (drift or GPS loss) coming due or
/// sounding. docs/metrics.md "New record alert".
@MainActor
enum SafetyEvents {
    /// How many have fired on this device since launch. Only ever grows.
    private(set) static var count = 0

    /// This device's anchor alarm, drift or GPS loss, due or sounding now: installed at
    /// launch on the iPhone (`AnchorWatch.ownsAudio`). The watch has no anchor watch.
    static var isAnchorAlarming: @MainActor () -> Bool = { false }

    static func fire() { count &+= 1 }
}

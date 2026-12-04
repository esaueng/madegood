import WaterKit

/// GPS fixes held back until the wrist motion has been analyzed up to them, so the engine
/// reads each fix with the same motion evidence live as session detail does after the
/// session (docs/metrics.md "Moving time and auto-pause"). The engine acts on evidence
/// known `evidenceDelay` before a fix; motion delivered later than that would otherwise
/// reach it a fix late, and the live totals would differ from session detail's for good.
///
/// A fix waits at most `maxWait` (motion stalled or missing), after which live and session
/// detail can still differ. Items leave in the order they came: an event held behind a fix
/// (`waitsForMotion` false) leaves with it, never before it.
struct FixHold<Item> {
    /// s.
    var maxWait = 3.0
    var evidenceDelay = PaddlingActivity.Rules().evidenceDelay
    private var held: [(t: Double, waits: Bool, item: Item)] = []

    var isEmpty: Bool { held.isEmpty }

    /// What is held, oldest first.
    var items: [Item] { held.map(\.item) }

    mutating func hold(_ item: Item, at t: Double, waitsForMotion: Bool = true) {
        held.append((t, waitsForMotion, item))
    }

    /// The fixes that can go to the engine now (`now`, on the fixes' clock), oldest first:
    /// those the motion has caught up with (`motionTime`, the latest analyzed motion sample
    /// on the same clock), and those held `maxWait` or longer. `force` releases all of them.
    mutating func release(motionTime: Double, now: Double, force: Bool = false) -> [Item] {
        var count = 0
        for entry in held {
            guard force || !entry.waits || motionTime >= entry.t - evidenceDelay || now - entry.t >= maxWait
            else { break }
            count += 1
        }
        let released = held.prefix(count).map(\.item)
        held.removeFirst(count)
        return released
    }
}

extension LiveMetrics.PauseState {
    /// The state to show while manual pauses and resumes (`queued`, oldest first) still wait
    /// behind held fixes: the controls, haptics and a second tap follow the user's last one,
    /// not the engine, which has not read it yet.
    func after(queued: [EventType]) -> Self {
        switch queued.last(where: { $0 == .pause || $0 == .resume }) {
        case .pause: .manuallyPaused
        // A manual resume moves the session on, from an auto-pause too.
        case .resume: .moving
        default: self
        }
    }
}

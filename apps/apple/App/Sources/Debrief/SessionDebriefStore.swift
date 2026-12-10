import Foundation
import Observation
import os
import WaterKit

/// Debriefs written this launch, per session and per input, so reopening a session does
/// not ask the model again. A draft is kept only after it passed `DebriefCheck`; it holds
/// the model's choices, not values, so a change of units writes it again without the model.
/// Failures are kept too, so a refused or rejected draft is not retried on every visit.
@MainActor
@Observable
final class SessionDebriefStore {
    enum Outcome: Equatable, Sendable {
        case ready(DebriefDraft)
        case failed
    }

    struct Key: Hashable, Sendable {
        var sessionID: UUID
        /// `DebriefInput.cacheKey`: the numbers the draft was written from.
        var input: String
    }

    static let shared = SessionDebriefStore(model: DebriefModels.shared)
    private static let log = Logger(subsystem: "app.madegood", category: "debrief")
    /// Debriefs kept at most; the oldest goes first.
    static let capacity = 64

    let model: any DebriefModel
    private var outcomes: [Key: Outcome] = [:]
    private var order: [Key] = []

    init(model: any DebriefModel) {
        self.model = model
    }

    static func key(sessionID: UUID, input: DebriefInput) -> Key {
        Key(sessionID: sessionID, input: input.cacheKey)
    }

    func cached(_ key: Key) -> Outcome? { outcomes[key] }

    /// The cached outcome, or a new draft from the model, checked against `input`. Returns
    /// nil, caching nothing, when the task is cancelled (the screen closed).
    func outcome(for key: Key, input: DebriefInput) async -> Outcome? {
        if let cached = outcomes[key] { return cached }
        // The prompt uses the sport's standard units, so the same numbers always make the
        // same prompt; the check does not depend on units.
        let display = LiveDisplay.standard(for: input.sport)
        let prompt = DebriefCheck.prompt(for: input) { SessionDebriefFormat.text($0, display: display) }
        let outcome: Outcome
        do {
            let draft = try await model.draft(instructions: DebriefCheck.instructions, prompt: prompt)
            try Task.checkCancellation()
            let checked = DebriefCheck.check(draft, input: input) { SessionDebriefFormat.text($0, display: display) }
            switch checked {
            case .success: outcome = .ready(draft)
            case .failure(.tooFewObservations(let kept, let rejected)):
                // Counts only: nothing the model chose reaches the log.
                Self.log.info("Debrief rejected: \(kept, privacy: .public) kept, \(rejected.count, privacy: .public) dropped")
                outcome = .failed
            }
            #if DEBUG
                Self.debugDump("DRAFT \(draft) -> \(checked)")
            #endif
        } catch {
            if Task.isCancelled || error is CancellationError { return nil }
            Self.log.info("Debrief not written: \(String(describing: type(of: error)), privacy: .public)")
            #if DEBUG
                Self.debugDump("ERROR \(error)")
            #endif
            outcome = .failed
        }
        store(outcome, for: key)
        return outcome
    }

    #if DEBUG
        /// `-printDebriefDrafts`: appends what the model wrote to a file in the app's temporary
        /// folder, to try the real model by hand. Never in Release.
        private static func debugDump(_ line: String) {
            guard ProcessInfo.processInfo.arguments.contains("-printDebriefDrafts") else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("debrief-drafts.txt")
            let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try? (old + line + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    #endif

    private func store(_ outcome: Outcome, for key: Key) {
        if outcomes.updateValue(outcome, forKey: key) == nil { order.append(key) }
        while order.count > Self.capacity { outcomes[order.removeFirst()] = nil }
    }
}

/// Fact values as the user reads them elsewhere in the app, and the debrief's sentences:
/// fixed wording around the fact labels and the app's own values. Nothing the model
/// produced is shown.
enum SessionDebriefFormat {
    static func sentence(_ observation: Debrief.Observation, display: LiveDisplay) -> String {
        switch observation {
        case .highlight(let fact):
            let value = unbroken(text(fact, display: display))
            return String(localized: "\(fact.label): \(value).")
        case .compare(let first, let second, let relation):
            let a = first.label
            let b = lowercasedLabel(second.label)
            let x = unbroken(text(first, display: display))
            let y = unbroken(text(second, display: display))
            switch (relation, comparison(first.kind)) {
            case (.same, _): return String(localized: "\(a) and \(b) were the same, \(x).")
            case (.higher, .speed): return String(localized: "\(a), \(x), was faster than \(b), \(y).")
            case (.lower, .speed): return String(localized: "\(a), \(x), was slower than \(b), \(y).")
            case (.higher, .length): return String(localized: "\(a), \(x), was longer than \(b), \(y).")
            case (.lower, .length): return String(localized: "\(a), \(x), was shorter than \(b), \(y).")
            case (.higher, .amount): return String(localized: "\(a), \(x), was higher than \(b), \(y).")
            case (.lower, .amount): return String(localized: "\(a), \(x), was lower than \(b), \(y).")
            }
        }
    }

    static func title(_ title: DebriefDraft.Title) -> String {
        switch title {
        case .steady: String(localized: "Steady session")
        case .brisk: String(localized: "Brisk session")
        case .easy: String(localized: "Easy session")
        case .laps: String(localized: "Lap session")
        }
    }

    /// A value never wraps between its number and its unit.
    static func unbroken(_ value: String) -> String {
        value.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    private enum Comparison { case speed, length, amount }

    private static func comparison(_ kind: DebriefInput.Kind) -> Comparison {
        switch kind {
        case .speed: .speed
        case .distance, .duration, .shortLength: .length
        case .count, .percent, .angle, .strokeRate, .lapNumber: .amount
        }
    }

    /// "Lap 2 average speed" → "lap 2 average speed"; "VMG upwind" stays as it is.
    static func lowercasedLabel(_ label: String) -> String {
        guard let first = label.first, first.isUppercase else { return label }
        let second = label.dropFirst().first
        if let second, second.isUppercase { return label }
        return first.lowercased() + label.dropFirst()
    }

    static func text(_ fact: DebriefInput.Fact, display: LiveDisplay) -> String {
        switch fact.kind {
        case .distance: return display.distance(fact.value)
        case .duration: return Formatting.duration(fact.value)
        case .speed: return display.speed(fact.value)
        case .count: return "\(Int(fact.value.rounded()))"
        case .percent: return "\(Int(fact.value.rounded())) %"
        case .angle: return "\(Int(fact.value.rounded()))°"
        case .strokeRate: return LiveDisplay.strokeRate(fact.value)
        case .shortLength: return display.distance.shortLength(fact.value).text
        case .lapNumber: return "lap \(Int(fact.value.rounded()))"
        }
    }
}

/// What the model chooses: which facts to point out and how two of them compare. The
/// model writes no text at all; the app writes every word of the debrief from fixed
/// sentences (docs/session-debrief.md, "Structured output").
public struct DebriefDraft: Sendable, Hashable, Codable {
    /// How the first of two facts compares with the second.
    public enum Relation: String, Sendable, Hashable, Codable, CaseIterable {
        /// The first value is larger: faster, longer or higher.
        case higher
        /// The first value is smaller.
        case lower
        /// Both values read the same in the user's units.
        case same
    }

    public enum Observation: Sendable, Hashable, Codable {
        /// One fact worth pointing out, by ID.
        case highlight(String)
        /// Two facts of the same kind, by ID, and how the first compares with the second.
        case compare(String, String, Relation)
    }

    /// A suggested session name, from a fixed list of names that state a fact the check
    /// can confirm: nothing that characterizes the session ("brisk", "steady").
    public enum Title: String, Sendable, Hashable, Codable, CaseIterable {
        /// Only for a session with at least two laps.
        case laps
    }

    public var observations: [Observation]
    public var title: Title?

    public init(observations: [Observation], title: Title?) {
        self.observations = observations
        self.title = title
    }
}

/// A checked debrief: the facts each observation names, every comparison true in the
/// units it was checked in. The app turns it into sentences.
public struct Debrief: Sendable, Hashable {
    public enum Observation: Sendable, Hashable {
        case highlight(DebriefInput.Fact)
        case compare(DebriefInput.Fact, DebriefInput.Fact, DebriefDraft.Relation)
    }

    public var observations: [Observation]
    public var suggestedTitle: DebriefDraft.Title?

    public init(observations: [Observation], suggestedTitle: DebriefDraft.Title?) {
        self.observations = observations
        self.suggestedTitle = suggestedTitle
    }
}

/// The instructions and prompt for the model, and the check on what it chose
/// (docs/session-debrief.md, "The check").
///
/// The model picks facts by ID and, for a comparison, a relation from a closed set. It
/// never writes a sentence, a number or a title, so there is no text to screen: the app
/// renders each observation from a fixed sentence with its own formatted values. The check
/// keeps an observation only when every fact it names is in the input and its relation
/// holds for the values as the user reads them; anything else is dropped on its own. With
/// fewer than two observations left, the debrief is not shown.
public enum DebriefCheck {
    public static let minimumObservations = 2
    public static let maximumObservations = 4

    /// Why one observation was dropped.
    public enum Rejection: Error, Equatable, Sendable {
        case unknownFact(String)
        /// A fact compared with itself.
        case sameFact
        /// Two facts of different kinds: a speed and a duration.
        case differentKinds
        /// Lap numbers are labels, not amounts.
        case notComparable
        /// The values say otherwise: "higher" for a smaller value, or "same" for values that
        /// read differently.
        case relationDoesNotHold
        /// The same observation again, in either order, or a highlight of a fact that a
        /// comparison already shows.
        case duplicate
    }

    public enum Failure: Error, Equatable, Sendable {
        /// Fewer than `minimumObservations` survived the check.
        case tooFewObservations(kept: Int, rejected: [Rejection])
    }

    // MARK: Prompt

    /// The session instructions: what to choose. There is nothing for the model to write.
    public static let instructions = """
        You choose what a short debrief of one water sports session points out, from \
        numbers a sports app has already measured. You do not write sentences or numbers: \
        the app writes the debrief from your choices.

        Rules:
        - Choose two to four observations.
        - An observation either highlights one fact, or compares two facts of the same kind \
        (two speeds, two durations, two distances, two stroke rates and so on).
        - For a comparison, give how the first fact's value compares with the second's: \
        higher when the first value is clearly larger (by 5 percent or more), lower when it \
        is clearly smaller, same when both values read the same.
        - Prefer comparisons that show something: between laps, between the two halves.
        - Use only fact IDs from the list, exactly as written.
        - Choose the title laps only when there are at least two laps; otherwise none.
        """

    /// The prompt: the notes, and each fact with its ID, kind, label and value as the
    /// user sees it, so the model can tell which facts compare and how.
    public static func prompt(for input: DebriefInput, format: (DebriefInput.Fact) -> String) -> String {
        var lines = ["Session notes:"]
        lines += input.notes.map { "- \($0)" }
        lines.append("")
        lines.append("Session facts (ID, kind: label = value):")
        for fact in input.facts {
            lines.append("- \(fact.id), \(fact.kind.rawValue): \(fact.label) = \(format(fact))")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Check

    /// The observations that hold, at most `maximumObservations`, and the title if it
    /// fits; or a failure when fewer than `minimumObservations` hold. `format` gives a
    /// value as the card writes it, and `alsoShown` every other way the app shows a value of
    /// that kind (see `verify`).
    public static func check(
        _ draft: DebriefDraft, input: DebriefInput, format: (DebriefInput.Fact) -> String,
        alsoShown: (DebriefInput.Fact) -> [String] = { _ in [] }
    ) -> Result<Debrief, Failure> {
        var checked: [Debrief.Observation] = []
        var rejected: [Rejection] = []
        for observation in draft.observations {
            switch verify(observation, input: input, format: format, alsoShown: alsoShown) {
            case .success(let observation):
                if checked.contains(where: { same($0, observation) }) {
                    rejected.append(.duplicate)
                } else {
                    checked.append(observation)
                }
            case .failure(let rejection):
                rejected.append(rejection)
            }
        }
        // A highlight says less than a comparison that shows the same value.
        let compared = Set(
            checked.flatMap { observation -> [String] in
                guard case .compare(let first, let second, _) = observation else { return [] }
                return [first.id, second.id]
            })
        var kept: [Debrief.Observation] = []
        for observation in checked {
            if case .highlight(let fact) = observation, compared.contains(fact.id) {
                rejected.append(.duplicate)
            } else if kept.count < maximumObservations {
                kept.append(observation)
            }
        }
        guard kept.count >= minimumObservations else {
            return .failure(.tooFewObservations(kept: kept.count, rejected: rejected))
        }
        return .success(Debrief(observations: kept, suggestedTitle: checkedTitle(draft.title, input: input)))
    }

    /// The smallest difference a "higher" or "lower" needs, relative to the larger value: 5 %.
    /// Below it, two figures may be one rounding apart in some format the app uses (a
    /// stroke rate of 62.4999 and 62.5001 spm reads 62 and 63), so a direction between them
    /// would rest on rounding rather than on a real difference.
    public static let minimumDifference = 0.05

    /// One observation with its facts, or why it does not hold.
    ///
    /// `format` gives a value as the card prints it; `alsoShown` gives it in every format the
    /// app uses for values of that kind (the same list, in the same order, for every fact of
    /// a kind). A comparison is decided on the values as displayed:
    ///
    /// - "same" holds only when the two read the same on the card and in every format;
    /// - "higher" or "lower" holds only when the values differ by at least
    ///   `minimumDifference`, read differently on the card and in every format, and the raw
    ///   order agrees. Every formatter rounds monotonically (a larger value never displays
    ///   as a smaller one), so when two values read differently the raw order is the order
    ///   the user reads, in every place the app shows them.
    ///
    /// Anything in between (values that read the same somewhere and differently elsewhere,
    /// or a difference too small to count) holds neither way, and the observation is dropped.
    public static func verify(
        _ observation: DebriefDraft.Observation, input: DebriefInput, format: (DebriefInput.Fact) -> String,
        alsoShown: (DebriefInput.Fact) -> [String] = { _ in [] }
    ) -> Result<Debrief.Observation, Rejection> {
        switch observation {
        case .highlight(let id):
            guard let fact = input.fact(id) else { return .failure(.unknownFact(id)) }
            return .success(.highlight(fact))
        case .compare(let firstID, let secondID, let relation):
            guard let first = input.fact(firstID) else { return .failure(.unknownFact(firstID)) }
            guard let second = input.fact(secondID) else { return .failure(.unknownFact(secondID)) }
            guard first.id != second.id else { return .failure(.sameFact) }
            guard first.kind == second.kind else { return .failure(.differentKinds) }
            guard first.kind != .lapNumber else { return .failure(.notComparable) }
            let (firstShown, secondShown) = ([format(first)] + alsoShown(first), [format(second)] + alsoShown(second))
            let readSame = firstShown == secondShown
            let readDifferent =
                firstShown.count == secondShown.count && zip(firstShown, secondShown).allSatisfy { $0 != $1 }
            let clearlyApart =
                abs(first.value - second.value) >= minimumDifference * max(abs(first.value), abs(second.value))
            let holds =
                switch relation {
                case .same: readSame
                case .higher: readDifferent && clearlyApart && first.value > second.value
                case .lower: readDifferent && clearlyApart && first.value < second.value
                }
            guard holds else { return .failure(.relationDoesNotHold) }
            return .success(.compare(first, second, relation))
        }
    }

    /// The title, or nil when there is none or it does not fit: "laps" needs two laps.
    public static func checkedTitle(_ title: DebriefDraft.Title?, input: DebriefInput) -> DebriefDraft.Title? {
        guard let title else { return nil }
        if title == .laps, (input.fact("lap_count")?.value ?? 0) < 2 { return nil }
        return title
    }

    /// Whether two checked observations say the same thing: the same fact, or the same
    /// pair in either order (a higher than b is b lower than a).
    static func same(_ a: Debrief.Observation, _ b: Debrief.Observation) -> Bool {
        switch (a, b) {
        case (.highlight(let x), .highlight(let y)): x.id == y.id
        case (.compare(let a1, let a2, _), .compare(let b1, let b2, _)):
            Set([a1.id, a2.id]) == Set([b1.id, b2.id])
        default: false
        }
    }
}

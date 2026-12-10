import SwiftUI
import WaterKit

/// The session debrief card (docs/session-debrief.md): a few sentences about this session's
/// numbers. The on-device model chooses what to point out; the app writes every word and
/// every value. Shown only
/// with the setting on and the model available. The session screen writes the debrief
/// (`load`) when it opens, not when this row scrolls into view, so scrolling never cancels
/// it; closing the screen does.
struct SessionDebriefSection: View {
    let phase: Phase
    let display: LiveDisplay
    /// Whether to offer the suggested title: only for a session without a name.
    let offersTitle: Bool
    let useTitle: (String) -> Void

    enum Phase: Equatable, Sendable {
        case writing
        case ready(input: DebriefInput, draft: DebriefDraft)
        case unavailable
    }

    var body: some View {
        Section {
            switch phase {
            case .writing:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Writing debrief…").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("debrief.writing")
            case .ready(let input, let draft):
                // Checked again in the current units: "the same" must read the same here.
                if case .success(let debrief) = DebriefCheck.check(draft, input: input, format: format) {
                    observations(debrief.observations.map { SessionDebriefFormat.sentence($0, display: display) })
                    if offersTitle, let title = debrief.suggestedTitle.map(SessionDebriefFormat.title) {
                        Button {
                            useTitle(title)
                        } label: {
                            LabeledContent {
                                Text("Use…").foregroundStyle(Color.accentColor)
                            } label: {
                                Text("Suggested name")
                                Text(title)
                            }
                            // The whole row takes the tap with the plain style.
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Suggested name, \(title)")
                        .accessibilityHint("Opens the name editor with this name filled in")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("debrief.useTitle")
                    }
                } else {
                    unavailable
                }
            case .unavailable:
                unavailable
            }
        } header: {
            Text("Debrief")
        } footer: {
            Text(
                "Chosen on this iPhone by Apple’s on-device model from this session’s numbers. MadeGood writes every sentence and figure and checks each comparison."
            )
        }
    }

    private func observations(_ sentences: [String]) -> some View {
        ForEach(sentences.indices, id: \.self) { index in
            Text(sentences[index])
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("debrief.observation.\(index)")
        }
    }

    private var unavailable: some View {
        Text("Debrief unavailable")
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("debrief.unavailable")
    }

    private func format(_ fact: DebriefInput.Fact) -> String {
        SessionDebriefFormat.text(fact, display: display)
    }

    /// The debrief for a selection: from the cache when these numbers were debriefed
    /// before, else from the model. Nil when cancelled. `writing` is called before the model
    /// is asked, so the card can say so.
    @MainActor
    static func load(
        sessionID: UUID, selection: SessionSelection, wind: Double?, strokes: StrokeAnalysis?,
        store: SessionDebriefStore = .shared, writing: () -> Void
    ) async -> Phase? {
        // The sailing analysis behind the maneuver facts takes a moment: off the main actor.
        let input = await Task.detached(priority: .utility) {
            DebriefInput(selection: selection, windFromDegreesTrue: wind, strokes: strokes)
        }.value
        guard !Task.isCancelled else { return nil }
        let key = SessionDebriefStore.key(sessionID: sessionID, input: input)
        if store.cached(key) == nil { writing() }
        guard let outcome = await store.outcome(for: key, input: input) else { return nil }
        switch outcome {
        case .ready(let draft): return .ready(input: input, draft: draft)
        case .failed: return .unavailable
        }
    }
}

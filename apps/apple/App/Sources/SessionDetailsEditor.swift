import SwiftUI
import UIKit
import WaterKit

/// Names a session and keeps notes on it. Both stay on this iPhone.
struct SessionDetailsEditor: View {
    let sport: Sport
    let save: (SessionDetails) throws -> Void
    @State private var name: String
    @State private var notes: String
    @State private var error: String?
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss
    private let original: SessionDetails

    private enum Field { case name, notes }

    /// `initialName` fills in the name field (a suggested name) without saving it: the
    /// stored name changes only if the user saves.
    init(
        details: SessionDetails, sport: Sport, initialName: String? = nil,
        save: @escaping (SessionDetails) throws -> Void
    ) {
        original = details
        self.sport = sport
        self.save = save
        _name = State(initialValue: initialName ?? details.name)
        _notes = State(initialValue: details.notes)
    }

    var body: some View {
        let edited = SessionDetails(name: name, notes: notes, windFromDegreesTrue: original.windFromDegreesTrue)
        NavigationStack {
            ThemedForm {
                Section {
                    TextField("Name", text: $name, prompt: Text(sport.displayName))
                        .focused($focus, equals: .name)
                        .submitLabel(.next)
                        .onSubmit { focus = .notes }
                        .accessibilityIdentifier("details.name")
                } header: {
                    Text("Name")
                } footer: {
                    if name.count > SessionDetails.maxNameLength {
                        Text("Names keep their first \(SessionDetails.maxNameLength) characters.")
                    }
                }
                Section {
                    TextField("Notes", text: $notes, prompt: Text("Conditions, gear, how it went"), axis: .vertical)
                        .lineLimit(5...)
                        .focused($focus, equals: .notes)
                        .accessibilityIdentifier("details.notes")
                } header: {
                    Text("Notes")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if notes.count > SessionDetails.maxNotesLength {
                            Text("Notes keep their first \(SessionDetails.maxNotesLength) characters.")
                        }
                        Text(
                            "Kept on this iPhone. They aren't uploaded or shared; an exported GPX file carries the name."
                        )
                    }
                }
            }
            .navigationTitle(original.hasNameOrNotes ? "Edit Name & Notes" : "Add Name & Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try save(edited)
                            dismiss()
                        } catch {
                            self.error = "Couldn't save the name and notes."
                        }
                    }
                    .disabled(edited == original)
                    .accessibilityIdentifier("details.save")
                }
            }
            .alert(
                "Name & Notes",
                isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
            ) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
        }
        .background {
            if !original.hasNameOrNotes {
                FocusAfterPresentation {
                    if focus == nil { focus = .name }
                }
                .accessibilityHidden(true)
            }
        }
        // Typing then swiping the sheet away shouldn't lose the edit silently.
        .interactiveDismissDisabled(edited != original)
    }

    /// Wait for UIKit to finish presenting the sheet before requesting keyboard focus.
    private struct FocusAfterPresentation: UIViewControllerRepresentable {
        let focus: () -> Void

        func makeUIViewController(context: Context) -> Controller {
            let controller = Controller()
            controller.focus = focus
            return controller
        }

        func updateUIViewController(_ controller: Controller, context: Context) {}

        final class Controller: UIViewController {
            var focus: (() -> Void)?

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                let focus = self.focus
                self.focus = nil
                focus?()
            }
        }
    }
}

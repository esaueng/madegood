#if MADEGOOD_VOYAGES
    import SwiftUI
    import WaterKit

    /// Review and edit a log entry before it is saved. Readings the on-device model filled
    /// are marked Unconfirmed until the user confirms, edits or clears them, and the entry
    /// can't be saved until none are left. Confirm All sits by Save too, so wet hands can
    /// confirm everything checked at a glance with one more tap.
    struct VoyageLogEditor: View {
        @State var form: VoyageLogForm
        let isNew: Bool
        let message: String?
        let save: (VoyageLogEntry) -> Bool
        let delete: (() -> Bool)?
        @Environment(\.dismiss) private var dismiss
        @State private var problem: String?

        var body: some View {
            NavigationStack {
                Form {
                    if let message {
                        Section {
                            Label(message, systemImage: "info.circle")
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("voyage.log.editorMessage")
                        }
                    }
                    if let transcript = form.transcript {
                        Section {
                            Text(transcript)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("voyage.log.transcript")
                        } header: {
                            Text("What You Said")
                        } footer: {
                            Text("The transcript is saved with the entry, as spoken.")
                        }
                    }
                    if !form.unconfirmed.isEmpty {
                        Section {
                            Button("Confirm All Readings", systemImage: "checkmark.circle") { form.confirmAll() }
                                .frame(minHeight: 44)
                                .accessibilityIdentifier("voyage.log.confirmAll")
                        } footer: {
                            Text(
                                "Apple Intelligence filled the readings marked Unconfirmed from what you said. Check each one: edit it, confirm it or clear it."
                            )
                        }
                    }
                    Section("Note") {
                        TextField("Note", text: $form.text, axis: .vertical)
                            .lineLimit(2...6)
                            .accessibilityIdentifier("voyage.log.note")
                        unconfirmed(.note)
                    }
                    wind
                    Section("Barometer") {
                        numberField("Barometer", text: $form.barometer, unit: "hPa", identifier: "voyage.log.barometer")
                        unconfirmed(.barometer)
                    }
                    sails
                    Section("Engine") {
                        Picker("Engine", selection: $form.engineOn) {
                            Text("Not set").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        }
                        .pickerStyle(.segmented)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("voyage.log.engine")
                        unconfirmed(.engine)
                    }
                    courseAndSpeed
                    Section("Sea State") {
                        Picker("Sea state", selection: $form.seaState) {
                            Text("Not set").tag(VoyageSeaState?.none)
                            ForEach(VoyageSeaState.allCases, id: \.self) { state in
                                Text("\(state.name) (\(state.douglas))").tag(VoyageSeaState?.some(state))
                            }
                        }
                        unconfirmed(.seaState)
                    }
                    Section {
                        DatePicker("Time", selection: $form.time)
                        if form.position != nil {
                            Label("The boat’s last saved position is kept with this entry.", systemImage: "location")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        if !form.unconfirmed.isEmpty {
                            Button {
                                form.confirmAll()
                            } label: {
                                Label("Confirm All Readings", systemImage: "checkmark.circle")
                                    .font(.title3.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 56)
                            }
                            .buttonStyle(.bordered)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .accessibilityIdentifier("voyage.log.confirmAllBySave")
                        }
                        if let problem {
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("voyage.log.problem")
                        }
                        Button(action: commit) {
                            Text("Save Entry")
                                .font(.title3.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 56)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("voyage.log.save")
                    }
                    if let delete {
                        Section {
                            Button("Delete Entry", role: .destructive) {
                                if delete() { dismiss() }
                            }
                        }
                    }
                }
                .navigationTitle(isNew ? "New Log Entry" : "Log Entry")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: commit)
                    }
                }
                .interactiveDismissDisabled(isNew && form.transcript != nil)
                .onChange(of: form) { problem = nil }
            }
        }

        private var wind: some View {
            Section("Wind") {
                HStack {
                    TextField(form.windUnit == .beaufort ? "Force" : "Speed", text: $form.windSpeed)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("voyage.log.windSpeed")
                    Picker("Unit", selection: $form.windUnit) {
                        ForEach(VoyageLogForm.WindUnit.allCases) { unit in
                            Text(unit.symbol).tag(unit)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("voyage.log.windUnit")
                }
                if form.windUnit == .beaufort {
                    Text("A Beaufort force is saved as the middle of its range, an approximate speed.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                unconfirmed(.windSpeed)
                numberField(
                    "Direction from", text: $form.windDirection, unit: "°T", identifier: "voyage.log.windDirection")
                unconfirmed(.windDirection)
            }
        }

        private var sails: some View {
            Section("Sails") {
                TextField("Sails set", text: $form.sails, axis: .vertical)
                    .accessibilityIdentifier("voyage.log.sails")
                unconfirmed(.sails)
                Picker("Reefs in the main", selection: $form.reefs) {
                    Text("Not set").tag(Int?.none)
                    Text("Full main").tag(Int?.some(0))
                    ForEach(1...4, id: \.self) { count in
                        Text(count == 1 ? "1 reef" : "\(count) reefs").tag(Int?.some(count))
                    }
                }
                unconfirmed(.reefs)
            }
        }

        private var courseAndSpeed: some View {
            Section("Course and Speed") {
                numberField("Course", text: $form.course, unit: "°T", identifier: "voyage.log.course")
                unconfirmed(.course)
                HStack {
                    TextField("Speed", text: $form.speed)
                        .keyboardType(.decimalPad)
                        .accessibilityIdentifier("voyage.log.speed")
                    Picker("Unit", selection: $form.speedUnit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { unit in
                            Text(unit.symbol).tag(unit)
                        }
                    }
                    .labelsHidden()
                }
                unconfirmed(.speed)
            }
        }

        private func numberField(_ title: String, text: Binding<String>, unit: String, identifier: String) -> some View
        {
            HStack {
                TextField(title, text: text)
                    .keyboardType(.decimalPad)
                    .accessibilityIdentifier(identifier)
                Text(unit).foregroundStyle(.secondary)
            }
        }

        /// The Unconfirmed mark under a field the model filled, with Confirm and Clear.
        @ViewBuilder private func unconfirmed(_ field: VoyageLogField) -> some View {
            if form.isUnconfirmed(field) {
                HStack(spacing: 12) {
                    Label("Unconfirmed", systemImage: "questionmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Confirm") { form.confirm(field) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("voyage.log.confirm.\(field.rawValue)")
                    Button("Clear", role: .destructive) { form.clear(field) }
                        .buttonStyle(.bordered)
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("voyage.log.unconfirmed.\(field.rawValue)")
            }
        }

        private func commit() {
            switch form.entry() {
            case .success(let entry):
                if save(entry) { dismiss() } else { problem = "Couldn’t save the entry. Try again." }
            case .failure(let error):
                problem = error.message
            }
        }
    }
#endif

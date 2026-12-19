#if MADEGOOD_VOYAGES
    import SwiftUI
    import UIKit
    import WaterKit

    extension View {
        /// The voyage screen's Export menu (#122, docs/voyage-log.md, "Export"): the log as
        /// PDF or CSV and the track as GPX, through the share sheet.
        func voyageExport(voyage: Voyage, recorder: VoyageRecorder) -> some View {
            modifier(VoyageExportMenu(voyage: voyage, recorder: recorder))
        }
    }

    private struct VoyageExportMenu: ViewModifier {
        let voyage: Voyage
        let recorder: VoyageRecorder
        @State private var share: SessionDetailView.ShareFile?
        @State private var failed = false

        func body(content: Content) -> some View {
            content
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Section {
                                Button("Log as PDF", systemImage: "doc.richtext") { export(.pdf) }
                                    .disabled(voyage.legs.isEmpty && voyage.log.isEmpty)
                                Button("Log as CSV", systemImage: "tablecells") { export(.csv) }
                                    .disabled(voyage.log.isEmpty)
                                Button("Track as GPX", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                                    export(.gpx)
                                }
                                .disabled(voyage.legs.isEmpty)
                            } header: {
                                Text("Exports contain precise locations and times.")
                            }
                        } label: {
                            Label("Export", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("voyage.export")
                    }
                }
                .sheet(item: $share) { file in
                    ShareSheet(url: file.url) { ExportFiles.discard(file.url) }
                }
                .alert("Couldn’t Export", isPresented: $failed) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("The voyage’s saved positions couldn’t be read.")
                }
        }

        private func export(_ format: VoyageExportFile.Format) {
            do {
                share = .init(url: try VoyageExportFile.write(format, voyage: voyage, recorder: recorder))
            } catch {
                failed = true
            }
        }
    }

    /// Writes a voyage export into the exports folder.
    enum VoyageExportFile {
        enum Format { case pdf, csv, gpx }

        @MainActor static func write(_ format: Format, voyage: Voyage, recorder: VoyageRecorder) throws -> URL {
            let base = RouteLibrary.fileName(for: voyage.name)
            let url: URL
            switch format {
            case .pdf:
                let legs = try legs(of: voyage, recorder: recorder)
                let stats = VoyageStats(
                    legs: legs, log: voyage.log, now: Date.now.timeIntervalSince1970, utcOffset: localOffset)
                url = try ExportFiles.url(named: "\(base) log.pdf")
                try VoyageLogPDF.data(
                    voyage: voyage, stats: stats, display: UserSettings.display(for: .sailing), timeZone: .current
                ).write(to: url, options: .atomic)
            case .csv:
                url = try ExportFiles.url(named: "\(base) log.csv")
                try Data(VoyageExport.csv(voyage.log).utf8).write(to: url, options: .atomic)
            case .gpx:
                let legs = try legs(of: voyage, recorder: recorder)
                url = try ExportFiles.url(named: "\(base).gpx")
                try Data(VoyageExport.gpx(name: voyage.name, legs: legs, log: voyage.log).utf8)
                    .write(to: url, options: .atomic)
            }
            return url
        }

        /// Every leg of `voyage` with its saved track.
        @MainActor static func legs(of voyage: Voyage, recorder: VoyageRecorder) throws -> [VoyageStats.Leg] {
            try voyage.legs.map { VoyageStats.Leg(leg: $0, track: try recorder.track(for: $0)) }
        }

        /// The device's offset from UTC at a Unix time, s.
        static func localOffset(_ time: TimeInterval) -> TimeInterval {
            TimeInterval(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: time)))
        }
    }

    /// A voyage's log as a paginated PDF: its stats, day's runs and every entry, in the
    /// sailing units and local time.
    enum VoyageLogPDF {
        /// US Letter where the locale measures in US units, A4 elsewhere, in points.
        static var pageSize: CGSize {
            Locale.current.measurementSystem == .us ? CGSize(width: 612, height: 792) : CGSize(width: 595.2, height: 841.8)
        }
        private static let margin: CGFloat = 48
        private static let footerHeight: CGFloat = 24
        static func data(
            voyage: Voyage, stats: VoyageStats, display: LiveDisplay, timeZone: TimeZone, pageSize: CGSize = pageSize
        ) -> Data {
            let text = text(voyage: voyage, stats: stats, display: display, timeZone: timeZone)
            let body = CGSize(width: pageSize.width - 2 * margin, height: pageSize.height - 2 * margin - footerHeight)
            let (storage, layout, containers) = pages(text, body: body)

            let format = UIGraphicsPDFRendererFormat()
            format.documentInfo = [kCGPDFContextTitle as String: voyage.name, kCGPDFContextCreator as String: "MadeGood"]
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: pageSize), format: format)
            // The storage owns the layout manager, and an optimized build may release it
            // after its last use, so keep it alive while the pages draw.
            return withExtendedLifetime(storage) {
                renderer.pdfData { context in
                    for (index, container) in containers.enumerated() {
                        context.beginPage()
                        let range = layout.glyphRange(for: container)
                        let origin = CGPoint(x: margin, y: margin)
                        layout.drawBackground(forGlyphRange: range, at: origin)
                        layout.drawGlyphs(forGlyphRange: range, at: origin)
                        let footer = NSAttributedString(
                            string: "\(voyage.name) · Page \(index + 1) of \(containers.count)",
                            attributes: [.font: UIFont.systemFont(ofSize: 8), .foregroundColor: UIColor.darkGray])
                        footer.draw(at: CGPoint(x: margin, y: pageSize.height - margin))
                    }
                }
            }
        }

        /// `text` laid out on pages with a body of `body`: one text container per page, until
        /// every glyph is placed, however many pages that takes. A page that places nothing
        /// ends it, since no later page could (a line taller than the page, which these fonts
        /// never make). The storage is returned to keep the layout alive.
        static func pages(_ text: NSAttributedString, body: CGSize) -> (NSTextStorage, NSLayoutManager, [NSTextContainer]) {
            let storage = NSTextStorage(attributedString: text)
            let layout = NSLayoutManager()
            storage.addLayoutManager(layout)
            var containers: [NSTextContainer] = []
            var placed = 0
            while placed < layout.numberOfGlyphs || containers.isEmpty {
                let container = NSTextContainer(size: body)
                container.lineFragmentPadding = 0
                layout.addTextContainer(container)
                layout.ensureLayout(for: container)
                let end = NSMaxRange(layout.glyphRange(for: container))
                if end <= placed, !containers.isEmpty {
                    layout.removeTextContainer(at: containers.count)
                    break
                }
                containers.append(container)
                placed = end
            }
            return (storage, layout, containers)
        }

        /// The document's text.
        static func text(voyage: Voyage, stats: VoyageStats, display: LiveDisplay, timeZone: TimeZone)
            -> NSAttributedString
        {
            let out = NSMutableAttributedString()
            func add(_ text: String, _ style: Style) {
                out.append(NSAttributedString(string: text + "\n", attributes: style.attributes))
            }
            var dateTime = Date.FormatStyle(date: .abbreviated, time: .shortened)
            dateTime.timeZone = timeZone
            var dateOnly = Date.FormatStyle(date: .abbreviated, time: .omitted)
            dateOnly.timeZone = timeZone

            add(voyage.name, .title)
            let times = voyage.legs.map(\.startedAt) + voyage.log.map(\.time)
            if let first = times.min(), let last = (voyage.legs.compactMap(\.endedAt) + times).max() {
                let span = [first, last].map { Date(timeIntervalSince1970: $0).formatted(dateOnly) }
                add(span[0] == span[1] ? span[0] : "\(span[0]) – \(span[1])", .subtitle)
            }
            add("Times are local (\(timeZone.localizedName(for: .shortGeneric, locale: .current) ?? timeZone.identifier)).", .subtitle)

            if !voyage.legs.isEmpty {
                add("Summary", .heading)
                let speed = { (value: Double?) in value.map { display.speed.display($0).text } ?? "–" }
                for (label, value) in [
                    ("Distance", display.distance.display(stats.distance).text),
                    ("Time under way", Formatting.duration(stats.timeUnderway)),
                    ("Under sail", Formatting.duration(stats.timeUnderSail)),
                    ("Under engine", Formatting.duration(stats.timeUnderEngine)),
                    ("Average speed", speed(stats.averageSpeed)),
                    ("Max speed (best minute)", speed(stats.maxSpeed)),
                    ("Nights at sea", stats.nightsAtSea.formatted()),
                ] {
                    add("\(label)\t\(value)", .row)
                }
                if !stats.daysRuns.isEmpty {
                    add("Day’s runs, noon to noon", .heading)
                    for run in stats.daysRuns {
                        let start = Date(timeIntervalSince1970: run.start)
                        let end = start.addingTimeInterval(86_400)
                        add(
                            "\(start.formatted(dateOnly)) – \(end.formatted(dateOnly))\t\(display.distance.display(run.distance).text)",
                            .row)
                    }
                }
            }

            add("Log", .heading)
            if voyage.log.isEmpty { add("No entries.", .body) }
            for entry in voyage.log.sorted(by: { $0.time < $1.time }) {
                let title = entry.kind.map { " — \($0.title)" } ?? ""
                add("\(Date(timeIntervalSince1970: entry.time).formatted(dateTime))\(title)", .entry)
                if let position = entry.position.flatMap(Self.position) { add(position, .detail) }
                // As in the log's rows: an engine entry's title already says the engine.
                var fields = entry.fields
                if entry.kind == .engineOn || entry.kind == .engineOff { fields.engineOn = nil }
                let readings = VoyageLogText.readings(fields, speedUnit: display.speed)
                if !readings.isEmpty { add(readings.joined(separator: " · "), .body) }
                let note = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !note.isEmpty { add(note, .body) }
                if let transcript = entry.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !transcript.isEmpty
                {
                    add("Spoken: “\(transcript)”", .detail)
                }
                if !entry.unconfirmed.isEmpty {
                    add("Unconfirmed readings (read from speech).", .detail)
                }
            }
            return out
        }

        /// Degrees and decimal minutes: 10°00.000′N 030°30.000′W. Nil for a position off
        /// the globe, which a damaged library could hold.
        static func position(_ position: VoyagePosition) -> String? {
            guard (-90...90).contains(position.latitude), (-180...180).contains(position.longitude) else { return nil }
            func part(_ value: Double, width: Int, positive: String, negative: String) -> String {
                let thousandths = Int((abs(value) * 60_000).rounded())
                let degrees = thousandths / 60_000
                let minutes = Double(thousandths % 60_000) / 1000
                let degreeText = String(degrees).leftPadded(to: width)
                let minuteText = String(format: "%06.3f", minutes)
                return "\(degreeText)°\(minuteText)′\(value < 0 ? negative : positive)"
            }
            return "\(part(position.latitude, width: 2, positive: "N", negative: "S")) "
                + "\(part(position.longitude, width: 3, positive: "E", negative: "W"))"
        }

        enum Style {
            case title, subtitle, heading, row, entry, body, detail

            var attributes: [NSAttributedString.Key: Any] {
                let paragraph = NSMutableParagraphStyle()
                var font = UIFont.systemFont(ofSize: 10)
                var color = UIColor.black
                switch self {
                case .title:
                    font = .boldSystemFont(ofSize: 20)
                    paragraph.paragraphSpacing = 4
                case .subtitle:
                    color = .darkGray
                case .heading:
                    font = .boldSystemFont(ofSize: 13)
                    paragraph.paragraphSpacingBefore = 14
                    paragraph.paragraphSpacing = 4
                case .row:
                    paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 200)]
                    paragraph.paragraphSpacing = 2
                case .entry:
                    font = .boldSystemFont(ofSize: 10)
                    paragraph.paragraphSpacingBefore = 8
                case .body:
                    break
                case .detail:
                    font = .systemFont(ofSize: 9)
                    color = .darkGray
                }
                return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
            }
        }
    }

    extension String {
        fileprivate func leftPadded(to width: Int) -> String {
            count >= width ? self : String(repeating: "0", count: width - count) + self
        }
    }
#endif

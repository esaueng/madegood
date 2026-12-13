import SwiftUI
import WaterKit

/// The start line during a sailing countdown: ping buttons for both ends, then distance and
/// time to the line, time to burn and the favored end. Shared by the watch's line page
/// and the iPhone countdown. `remaining` is the countdown's time left, s.
struct StartLinePanel: View {
    let startLine: StartLineController
    let remaining: Double
    let display: LiveDisplay
    /// The watch's smaller type and tighter spacing.
    var compact = false

    var body: some View {
        let reading = startLine.reading(remaining: remaining)
        VStack(spacing: compact ? 4 : 10) {
            // Side by side, or stacked when large text doesn't fit on one line (at the
            // largest sizes the names broke mid-word).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: compact ? 6 : 12) {
                    pingButton(.pin)
                    pingButton(.boat)
                }
                VStack(spacing: compact ? 6 : 10) {
                    pingButton(.pin)
                    pingButton(.boat)
                }
            }
            if let failed = startLine.lastPingFailed {
                Text(failed.failureMessage)
                    .font(compact ? .caption2 : .footnote)
                    .foregroundStyle(Theme.startWarning)
                    .accessibilityIdentifier("startLine.pingFailed")
            }
            if reading.line != nil {
                readings(reading)
            } else if startLine.hasUnusableEnds {
                Text("Ends too close or too far apart. Ping again.")
                    .font(compact ? .caption2 : .footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                let hint = if startLine.ping(.pin) != nil {
                    "Ping the boat"
                } else if startLine.ping(.boat) != nil {
                    "Ping the pin"
                } else {
                    "Ping both ends"
                }
                Text(hint)
                    .font(compact ? .caption2 : .footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Text("Not for navigation")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("startLine.notForNavigation")
        }
    }

    @ViewBuilder
    private func readings(_ reading: StartLineController.Reading) -> some View {
        if let position = reading.position {
            VStack(spacing: 0) {
                Text(display.lineDistance(position.distance))
                    .font(.system(size: compact ? 30 : 44, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(position.isOver ? Theme.startWarning : .primary)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text(
                    position.isOver ? "Over the line" : (position.isBetweenEnds ? "to line" : "to line (outside ends)")
                )
                .font(compact ? .caption2 : .footnote.weight(.semibold))
                .foregroundStyle(position.isOver ? Theme.startWarning : .secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                position.isOver
                    ? "Over the line by \(display.lineDistance(position.distance))"
                    : "\(display.lineDistance(position.distance)) to line"
            )
            .accessibilityIdentifier("startLine.distance")
            HStack(spacing: compact ? 10 : 24) {
                value(
                    title: "Time to line", text: position.timeToLine.map { Formatting.elapsed($0.rounded()) } ?? "–",
                    id: "startLine.timeToLine")
                value(
                    title: (reading.timeToBurn ?? 0) < -0.5 ? "Late" : "Burn",
                    text: reading.timeToBurn.map { Formatting.elapsed(abs($0).rounded()) } ?? "–", id: "startLine.burn",
                    warning: (reading.timeToBurn ?? 0) < -0.5)
            }
        } else {
            Text("Waiting for GPS")
                .font(compact ? .caption2 : .footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("startLine.waiting")
        }
        if let bias = reading.bias {
            Text("Favored: \(LiveDisplay.bias(bias))")
                .font(compact ? .caption2 : .footnote.weight(.semibold))
                .foregroundStyle(compact ? Theme.brightPetrol : Color.accentColor)
                .accessibilityLabel(
                    bias.favoured == nil
                        ? "Line square to the wind"
                        : "\(bias.favoured == .pin ? "Pin" : "Boat") end favored by \(Int(abs(bias.degrees).rounded())) degrees"
                )
                .accessibilityIdentifier("startLine.bias")
        }
    }

    private func value(title: String, text: String, id: String, warning: Bool = false) -> some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(text)
                .font((compact ? Font.body : .title3).weight(.semibold).monospacedDigit())
                .foregroundStyle(warning ? Theme.startWarning : .primary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) \(text)")
        .accessibilityIdentifier(id)
    }

    private func pingButton(_ end: StartLineEnd) -> some View {
        let name = end == .pin ? "Pin" : "Boat"
        let isSet = startLine.ping(end) != nil
        let isPending = startLine.pending == end
        return Button {
            startLine.startPing(end)
        } label: {
            let layout = compact ? AnyLayout(VStackLayout(spacing: 1)) : AnyLayout(HStackLayout(spacing: 4))
            layout {
                if isPending {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: isSet ? "checkmark.circle.fill" : (end == .pin ? "flag" : "ferry"))
                }
                Text(end == .pin ? "Pin end" : name)
            }
            .font((compact ? Font.caption2 : .headline).weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            // 44 pt on both devices: these are tapped with wet hands at the gun.
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glass)
        // The accent adapts to the mode (bright petrol read 2.4:1 on light glass); the
        // watch is always dark, where bright petrol is its accent.
        .tint(isSet ? (compact ? Theme.brightPetrol : Color.accentColor) : nil)
        .disabled(startLine.pending != nil)
        .accessibilityLabel(isPending ? "Pinging \(name.lowercased()) end" : "Ping \(name.lowercased()) end")
        .accessibilityValue(isSet ? "Set" : "Not set")
        .accessibilityIdentifier("startLine.ping.\(end.rawValue)")
    }
}

private extension StartLineEnd {
    var endName: String { self == .pin ? "Pin end" : "Boat end" }
    var failureMessage: String { endName + ": no GPS" }
}

/// The start check's warning after the gun: over ("OCS: return"), possibly over, or
/// unknown (no GPS at the gun). Shown on the session screens until the boat is back
/// behind the line, the user dismisses it, or it times out.
struct OCSBanner: View {
    /// Amber for a start over or near the line, gray when the start could not be checked.
    static func fill(for check: StartCheck) -> Color {
        check == .unknown ? StartLineBanner.gray : Theme.startWarningFill
    }

    let warning: OCSWarning
    let display: LiveDisplay
    var compact = false
    var reduced = false
    var failedPing: StartLineEnd? = nil
    let dismiss: () -> Void

    private var title: String {
        switch warning.check {
        case .over: "OCS: return"
        case .possiblyOver: "Possibly OCS"
        case .unknown: "OCS unknown"
        case .clear: ""
        }
    }

    private var detail: String {
        switch warning.check {
        case .over(let distance): "Over by \(display.lineDistance(distance)) at the start"
        case .possiblyOver(let distance): "Within \(display.lineDistance(distance)) of the line, inside GPS error"
        case .unknown: "No GPS fix at the start"
        case .clear: ""
        }
    }

    var body: some View {
        HStack(spacing: compact ? 2 : 8) {
            if !compact {
                Image(systemName: warning.check == .unknown ? "location.slash" : "exclamationmark.triangle.fill")
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(compact ? .footnote.bold() : .headline.bold())
                    .minimumScaleFactor(0.85)
                if compact, case .over(let distance) = warning.check {
                    Text("\(display.lineDistance(distance)) over")
                        .font(.caption2)
                        .accessibilityLabel(detail)
                } else {
                    Text(detail).font(compact ? .caption2 : .footnote)
                }
                if let failedPing {
                    Text(failedPing.failureMessage)
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .font(.caption2.bold())
                        .accessibilityIdentifier("ocs.failedPing")
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss start warning")
            .accessibilityIdentifier("ocs.dismiss")
        }
        .foregroundStyle(reduced ? Self.fill(for: warning.check) : StartLineBanner.ink)
        .padding(.horizontal, compact ? 8 : 12)
        .padding(.vertical, compact ? 2 : 12)
        .background(reduced ? Color.black : Self.fill(for: warning.check), in: .rect(cornerRadius: compact ? 12 : 16))
        .overlay { if reduced { StartLineBanner.dimmedOutline(compact: compact) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ocs.banner")
    }
}

/// A start line ping that failed at the gun or just before it, when the countdown screen
/// that would have shown it is gone.
struct PingFailedBanner: View {
    let end: StartLineEnd
    var compact = false
    var reduced = false
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if compact {
                Image(systemName: "location.slash").font(.caption2).accessibilityHidden(true)
                Text(end.endName + "\nNo GPS")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .accessibilityLabel(end.failureMessage)
            } else {
                Image(systemName: "location.slash")
                Text(end.failureMessage)
                    .font(.subheadline.weight(.semibold))
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("pingFailed.dismiss")
        }
        .foregroundStyle(reduced ? StartLineBanner.gray : StartLineBanner.ink)
        .padding(.horizontal, compact ? 8 : 12)
        .padding(.vertical, compact ? 2 : 12)
        .background(reduced ? Color.black : StartLineBanner.gray, in: .rect(cornerRadius: compact ? 12 : 16))
        .overlay { if reduced { StartLineBanner.dimmedOutline(compact: compact) } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pingFailed.banner")
    }
}

/// The start warnings' colors. Dark text: white on coral (2.8:1) and on gray fell short of
/// the 4.5:1 that small text needs (simulator QA of #186).
enum StartLineBanner {
    static func dimmedOutline(compact: Bool) -> some View {
        RoundedRectangle(cornerRadius: compact ? 12 : 16)
            .strokeBorder(gray, lineWidth: 1)
            .allowsHitTesting(false)
    }

    static let ink = Color.black
    static let gray = Color(white: 0.56)
}

#if MADEGOOD_VOYAGES
    import Foundation

    /// Where the boat's instruments are on the local network (#128, docs/instruments.md):
    /// a Wi-Fi gateway sending NMEA 0183 over TCP or UDP, or a Signal K server. Kept on this
    /// iPhone only; it isn't a synced setting.
    struct InstrumentSource: Codable, Equatable, Sendable {
        enum Kind: String, Codable, CaseIterable, Sendable {
            case nmeaTCP, nmeaUDP, signalK

            /// The port most gateways and servers use: 10110 is NMEA 0183's IANA port, 3000
            /// Signal K server's.
            var defaultPort: UInt16 { self == .signalK ? 3000 : 10110 }

            /// UDP listens on this iPhone, so there is no address to connect to.
            var needsHost: Bool { self != .nmeaUDP }
        }

        var kind: Kind
        var host: String
        var port: UInt16

        static let `default` = InstrumentSource(kind: .nmeaTCP, host: "", port: Kind.nmeaTCP.defaultPort)

        /// The host without surrounding spaces.
        var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

        var isComplete: Bool {
            port > 0 && (!kind.needsHost || Self.isHost(trimmedHost))
        }

        /// A host name or an IPv4 or IPv6 address: letters, digits and `.-:%`, nothing that
        /// would make it a path or a URL.
        static func isHost(_ text: String) -> Bool {
            let bare = text.hasPrefix("[") && text.hasSuffix("]") ? String(text.dropFirst().dropLast()) : text
            return !bare.isEmpty && bare.count <= 253
                && bare.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-:%".unicodeScalars.contains($0)) }
        }

        /// The Signal K stream for this boat only (`subscribe=self`).
        var signalKURL: URL? {
            guard kind == .signalK, isComplete else { return nil }
            var host = trimmedHost
            if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
            return URL(string: "ws://\(host):\(port)/signalk/v1/stream?subscribe=self")
        }

        // MARK: Storage

        enum Key {
            static let source = "instruments.source"
            static let enabled = "instruments.enabled"
        }

        static func load(from defaults: UserDefaults) -> InstrumentSource {
            defaults.data(forKey: Key.source).flatMap { try? JSONDecoder().decode(InstrumentSource.self, from: $0) }
                ?? .default
        }

        func save(to defaults: UserDefaults) {
            if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Key.source) }
        }
    }
#endif

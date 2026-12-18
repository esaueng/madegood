/// One NMEA 0183 sentence, framed and checked (#129): `$IIMWV,045.0,R,12.5,N,A*hh`,
/// optionally after an NMEA 4.10 tag block (`\c:946728000,s:GW01*hh\`) as gateways and
/// log files add. `!` sentences (AIS) are framed too; `NMEADecoder` reads none of them.
///
/// The checksum, when present, must match. A sentence without one is accepted
/// (`hasChecksum` false): NMEA 0183 makes it optional for most sentences, and some
/// instruments leave it out. Over TCP and UDP the transport has its own check.
public struct NMEASentence: Equatable, Sendable {
    /// `$` (parametric) or `!` (encapsulated, e.g. AIS).
    public var start: Character
    /// The talker ID (`GP`, `II`, ...), or `P` for a proprietary sentence.
    public var talker: String
    /// The sentence type (`MWV`), or the rest of a proprietary address (`CDIN`).
    public var type: String
    /// The data fields after the address, empty ones kept.
    public var fields: [String]
    public var hasChecksum: Bool
    /// The tag block's parameters (`c`, `s`, ...), empty without one.
    public var tags: [String: String]

    /// The tag block's time (`c:`), seconds since 1970. NMEA 4.10 gives seconds; values
    /// too large for that are read as milliseconds, as some loggers write them.
    public var tagTime: Double? {
        guard let value = tags["c"].flatMap(Double.init), value.isFinite, value >= 0 else { return nil }
        return value > 100_000_000_000 ? value / 1000 : value
    }

    /// Longest sentence accepted, characters after any tag block. NMEA 0183 allows 82
    /// with CR LF; some gateways write longer ones (XDR with many transducers).
    public static let maxLength = 256

    public enum ParseError: Error, Equatable, Sendable {
        case empty
        /// No `$` or `!` where the sentence should start.
        case noStart
        case tooLong
        /// A character outside printable ASCII.
        case badCharacter
        case badTagBlock
        case badChecksum
        case badAddress
    }

    public init(
        start: Character = "$", talker: String, type: String, fields: [String], hasChecksum: Bool = true,
        tags: [String: String] = [:]
    ) {
        self.start = start
        self.talker = talker
        self.type = type
        self.fields = fields
        self.hasChecksum = hasChecksum
        self.tags = tags
    }

    /// Parses one line; surrounding whitespace and CR LF are ignored.
    public static func parse(_ line: String) -> Result<NMEASentence, ParseError> {
        var text = Substring(line.trimmingASCIIWhitespace())
        guard !text.isEmpty else { return .failure(.empty) }
        guard text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            return .failure(.badCharacter)
        }
        var tags: [String: String] = [:]
        if text.first == "\\" {
            let rest = text.dropFirst()
            guard let end = rest.firstIndex(of: "\\") else { return .failure(.badTagBlock) }
            guard let parsed = parseTagBlock(rest[..<end]) else { return .failure(.badTagBlock) }
            tags = parsed
            text = rest[rest.index(after: end)...]
        }
        guard let start = text.first, start == "$" || start == "!" else { return .failure(.noStart) }
        guard text.count <= maxLength else { return .failure(.tooLong) }
        let checked = checkedBody(text.dropFirst())
        guard let (body, hasChecksum) = checked else { return .failure(.badChecksum) }
        var fields = body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let address = fields.removeFirst()
        guard address.count >= 2, address.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return .failure(.badAddress)
        }
        let talker: String
        let type: String
        if start == "$", address.first == "P" {
            talker = "P"
            type = String(address.dropFirst())
        } else {
            guard address.count >= 5 else { return .failure(.badAddress) }
            talker = String(address.prefix(2))
            type = String(address.dropFirst(2))
        }
        return .success(
            NMEASentence(
                start: start, talker: talker, type: type, fields: fields, hasChecksum: hasChecksum, tags: tags))
    }

    /// The sentence as a line, without CR LF, with its checksum and any tag block (`tags`
    /// in key order, so the output is stable).
    public var line: String {
        let body = ([talker == "P" ? "P" + type : talker + type] + fields).joined(separator: ",")
        var text = String(start) + body
        if hasChecksum { text += "*" + Self.hex(Self.checksum(body)) }
        guard !tags.isEmpty else { return text }
        let tagBody = tags.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        return "\\" + tagBody + "*" + Self.hex(Self.checksum(Substring(tagBody))) + "\\" + text
    }

    /// The XOR of the characters' bytes (between the start and `*`).
    public static func checksum<S: StringProtocol>(_ body: S) -> UInt8 {
        body.utf8.reduce(0, ^)
    }

    static func hex(_ value: UInt8) -> String {
        let digits = Array("0123456789ABCDEF")
        return String([digits[Int(value >> 4)], digits[Int(value & 0x0F)]])
    }

    /// The body before `*hh`, if its checksum matches, or the whole text without one.
    private static func checkedBody(_ text: Substring) -> (Substring, Bool)? {
        guard let star = text.lastIndex(of: "*") else { return (text, false) }
        let digits = text[text.index(after: star)...]
        guard digits.count == 2, let expected = UInt8(digits, radix: 16) else { return nil }
        let body = text[..<star]
        return checksum(body) == expected ? (body, true) : nil
    }

    /// `key:value,...*hh`: a checksum is required in a tag block.
    private static func parseTagBlock(_ text: Substring) -> [String: String]? {
        guard let (body, hasChecksum) = checkedBody(text), hasChecksum else { return nil }
        var tags: [String: String] = [:]
        for part in body.split(separator: ",") {
            guard let colon = part.firstIndex(of: ":") else { return nil }
            let key = String(part[..<colon])
            guard !key.isEmpty else { return nil }
            tags[key] = String(part[part.index(after: colon)...])
        }
        return tags
    }
}

/// Splits a byte stream into lines (#129): TCP delivers sentences in arbitrary chunks,
/// a UDP datagram can hold several. Lines end at CR, LF or both. A line longer than
/// `maxLineBytes` is dropped up to its end, so a stream of garbage can't grow the
/// buffer.
public struct NMEALineReader: Sendable {
    public static let maxLineBytes = 1024
    private var pending: [UInt8] = []
    private var discarding = false

    public init() {}

    /// The lines completed by `bytes`, not empty ones.
    public mutating func append<Bytes: Sequence>(_ bytes: Bytes) -> [String] where Bytes.Element == UInt8 {
        var lines: [String] = []
        for byte in bytes {
            if byte == 0x0A || byte == 0x0D {
                if !discarding, !pending.isEmpty { lines.append(String(decoding: pending, as: UTF8.self)) }
                pending.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                pending.append(byte)
                if pending.count > Self.maxLineBytes {
                    pending.removeAll(keepingCapacity: true)
                    discarding = true
                }
            }
        }
        return lines
    }

    /// The last line, if the stream ended without a line end (a UDP datagram, a file).
    public mutating func finish() -> String? {
        defer {
            pending.removeAll()
            discarding = false
        }
        return discarding || pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }
}

extension String {
    func trimmingASCIIWhitespace() -> Substring {
        // "\r\n" is one Character in Swift.
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" || $0 == "\r\n" }
        guard let first = firstIndex(where: { !isSpace($0) }), let last = lastIndex(where: { !isSpace($0) }) else {
            return ""
        }
        return self[first...last]
    }
}

import Foundation
import SyncKit

/// One frame of the nearby sync protocol v1 (docs/formats.md, "Nearby sync v1"), sent inside
/// a TLS connection that only devices holding the same key (or, when pairing, the same
/// invitation) can open. Records travel as the same sealed envelopes iCloud stores.
enum NearbyFrame: Equatable, Sendable {
    /// The first frame each way: the protocol and its version.
    case hello(version: UInt8)
    /// The newest version of records the sender holds, by opaque name. A long inventory
    /// comes in several frames; the last is `final`.
    case inventory([NearbyItem], final: Bool)
    /// Records the sender wants, by opaque name; the last frame is `final`.
    case request([String], final: Bool)
    /// A requested record: its opaque name and envelope.
    case record(name: String, envelope: Data)
    /// A requested record the sender has nothing (newer) of now.
    case absent(name: String)
    /// Every record of the sender's oldest unanswered request was sent.
    case served
    /// Pairing: the joining device asks for the key.
    case pairingRequest(version: UInt8)
    /// Pairing: the sync key, sealed with `PairingInvitation.seal`.
    case pairingKey(Data)
}

/// A record's newest version as an inventory lists it.
struct NearbyItem: Equatable, Sendable {
    var name: String
    var stamp: SyncStamp
}

enum NearbyProtocolError: Error, Equatable, Sendable {
    /// A frame that breaks the format: unknown type, bad lengths, a name that isn't opaque.
    case malformed
    /// A frame or a list longer than the protocol allows.
    case oversized
    /// A frame that doesn't belong at this point (a second hello, records nobody asked for).
    case unexpected
    /// The other side speaks another version.
    case unsupportedVersion
    /// Nothing arrived for too long, or the connection closed.
    case closed
}

/// The frame format: a 4-byte big-endian length of what follows, a type byte, the payload.
enum NearbyWire {
    static let version: UInt8 = 1
    static let syncMagic = Data("MGNS".utf8)
    static let pairingMagic = Data("MGNP".utf8)

    /// The largest frame other than a record: type and payload.
    static let maximumControlLength = 1 << 20
    /// The largest envelope a record frame carries. Larger records don't sync nearby.
    static let maximumEnvelopeLength = 256 << 20
    /// Items or names in one inventory or request frame.
    static let maximumItemsPerFrame = 4096
    /// Items or names in one inventory or request, across its frames.
    static let maximumItems = 250_000
    /// A pairing key frame: a sealed 32-byte key is 60 bytes.
    static let maximumPairingKeyLength = 256

    static let nameLength = 64

    enum Kind: UInt8 {
        case hello = 1
        case inventory = 2
        case request = 3
        case record = 4
        case absent = 5
        case served = 6
        case pairingRequest = 16
        case pairingKey = 17
    }

    /// The longest a frame of this type may be (type byte and payload); nil for an unknown
    /// type, which closes the connection.
    static func maximumLength(type: UInt8) -> Int? {
        switch Kind(rawValue: type) {
        case .record: 1 + nameLength + maximumEnvelopeLength
        case .none: nil
        default: maximumControlLength
        }
    }

    // MARK: Encoding

    static func encode(_ frame: NearbyFrame) throws -> Data {
        var body = Data()
        switch frame {
        case .hello(let version):
            body.append(Kind.hello.rawValue)
            body.append(syncMagic)
            body.append(version)
        case .inventory(let items, let final):
            guard items.count <= maximumItemsPerFrame else { throw NearbyProtocolError.oversized }
            body.append(Kind.inventory.rawValue)
            body.append(final ? 1 : 0)
            body.appendUInt32(UInt32(items.count))
            for item in items {
                try appendName(item.name, to: &body)
                let device = Data(item.stamp.device.utf8)
                guard (0...SyncStamp.maximumRevision).contains(item.stamp.revision), !device.isEmpty,
                    device.count <= SyncStamp.maximumDeviceByteCount
                else { throw NearbyProtocolError.malformed }
                body.appendUInt64(UInt64(item.stamp.revision))
                body.append(UInt8(device.count))
                body.append(device)
            }
        case .request(let names, let final):
            guard names.count <= maximumItemsPerFrame else { throw NearbyProtocolError.oversized }
            body.append(Kind.request.rawValue)
            body.append(final ? 1 : 0)
            body.appendUInt32(UInt32(names.count))
            for name in names { try appendName(name, to: &body) }
        case .record(let name, let envelope):
            guard envelope.count <= maximumEnvelopeLength else { throw NearbyProtocolError.oversized }
            body.append(Kind.record.rawValue)
            try appendName(name, to: &body)
            body.append(envelope)
        case .absent(let name):
            body.append(Kind.absent.rawValue)
            try appendName(name, to: &body)
        case .served:
            body.append(Kind.served.rawValue)
        case .pairingRequest(let version):
            body.append(Kind.pairingRequest.rawValue)
            body.append(pairingMagic)
            body.append(version)
        case .pairingKey(let sealed):
            guard sealed.count <= maximumPairingKeyLength else { throw NearbyProtocolError.oversized }
            body.append(Kind.pairingKey.rawValue)
            body.append(sealed)
        }
        guard let limit = maximumLength(type: body[body.startIndex]), body.count <= limit else {
            throw NearbyProtocolError.oversized
        }
        var frame = Data(capacity: 4 + body.count)
        frame.appendUInt32(UInt32(body.count))
        frame.append(body)
        return frame
    }

    private static func appendName(_ name: String, to data: inout Data) throws {
        guard SyncKey.isOpaqueName(name) else { throw NearbyProtocolError.malformed }
        data.append(Data(name.utf8))
    }

    // MARK: Decoding

    /// The length a frame header announces, checked against its type's limit. `header` is
    /// the first 5 bytes: length and type.
    static func bodyLength(header: Data) throws -> Int {
        guard header.count == 5 else { throw NearbyProtocolError.malformed }
        let bytes = [UInt8](header)
        let length = Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
        guard let limit = maximumLength(type: bytes[4]) else { throw NearbyProtocolError.malformed }
        guard length >= 1 else { throw NearbyProtocolError.malformed }
        guard length <= limit else { throw NearbyProtocolError.oversized }
        return length
    }

    /// Decodes a frame's type and payload (what follows the length). Never traps on any
    /// input: anything that isn't a valid frame throws.
    static func decode(body: Data) throws -> NearbyFrame {
        var reader = Reader(Data(body))
        guard let kind = Kind(rawValue: try reader.byte()) else { throw NearbyProtocolError.malformed }
        let frame: NearbyFrame
        switch kind {
        case .hello:
            guard try reader.bytes(4) == syncMagic else { throw NearbyProtocolError.malformed }
            frame = .hello(version: try reader.byte())
        case .inventory:
            let final = try reader.flag()
            let count = try reader.count()
            var items: [NearbyItem] = []
            items.reserveCapacity(count)
            for _ in 0..<count {
                let name = try reader.name()
                let revision = try reader.uint64()
                guard revision <= UInt64(SyncStamp.maximumRevision) else { throw NearbyProtocolError.malformed }
                let deviceLength = Int(try reader.byte())
                guard deviceLength > 0, let device = String(data: try reader.bytes(deviceLength), encoding: .utf8)
                else { throw NearbyProtocolError.malformed }
                items.append(NearbyItem(name: name, stamp: SyncStamp(revision: Int64(revision), device: device)))
            }
            frame = .inventory(items, final: final)
        case .request:
            let final = try reader.flag()
            let count = try reader.count()
            var names: [String] = []
            names.reserveCapacity(count)
            for _ in 0..<count { names.append(try reader.name()) }
            frame = .request(names, final: final)
        case .record:
            let name = try reader.name()
            frame = .record(name: name, envelope: reader.rest())
        case .absent:
            frame = .absent(name: try reader.name())
        case .served:
            frame = .served
        case .pairingRequest:
            guard try reader.bytes(4) == pairingMagic else { throw NearbyProtocolError.malformed }
            frame = .pairingRequest(version: try reader.byte())
        case .pairingKey:
            let sealed = reader.rest()
            guard !sealed.isEmpty, sealed.count <= maximumPairingKeyLength else { throw NearbyProtocolError.malformed }
            frame = .pairingKey(sealed)
        }
        guard reader.isAtEnd else { throw NearbyProtocolError.malformed }
        return frame
    }

    private struct Reader {
        let data: Data
        var offset = 0

        init(_ data: Data) { self.data = data }

        var isAtEnd: Bool { offset == data.count }

        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, data.count - offset >= count else { throw NearbyProtocolError.malformed }
            defer { offset += count }
            return data.subdata(in: offset..<offset + count)
        }

        mutating func byte() throws -> UInt8 { try bytes(1)[0] }

        mutating func flag() throws -> Bool {
            switch try byte() {
            case 0: false
            case 1: true
            default: throw NearbyProtocolError.malformed
            }
        }

        mutating func uint32() throws -> UInt32 {
            try bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func uint64() throws -> UInt64 {
            try bytes(8).reduce(0) { $0 << 8 | UInt64($1) }
        }

        /// A list's item count, within the per-frame limit.
        mutating func count() throws -> Int {
            let count = Int(try uint32())
            guard count <= NearbyWire.maximumItemsPerFrame else { throw NearbyProtocolError.oversized }
            return count
        }

        mutating func name() throws -> String {
            let name = String(decoding: try bytes(NearbyWire.nameLength), as: UTF8.self)
            guard SyncKey.isOpaqueName(name) else { throw NearbyProtocolError.malformed }
            return name
        }

        mutating func rest() -> Data {
            defer { offset = data.count }
            return data.subdata(in: offset..<data.count)
        }
    }
}

extension Data {
    fileprivate mutating func appendUInt32(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
    }

    fileprivate mutating func appendUInt64(_ value: UInt64) {
        append(contentsOf: (0..<8).reversed().map { UInt8(value >> (UInt64($0) * 8) & 0xff) })
    }
}

/// Where frames go: a TLS connection in the app (`NWFrameChannel`), an in-memory pipe in
/// tests. Sends keep their order and never interleave; `receive` throws once the channel
/// closed, or on a frame that breaks the format (which closes it).
protocol NearbyChannel: AnyObject, Sendable {
    func send(_ frame: NearbyFrame) async throws
    func receive() async throws -> NearbyFrame
    /// When bytes last moved either way, for the idle timeout.
    var lastActivity: Date { get }
    func close()
}

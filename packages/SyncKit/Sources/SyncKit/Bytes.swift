import Foundation

/// Big-endian binary encoding for envelope headers and authenticated data.
struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ value: UInt8) { data.append(value) }

    mutating func u16(_ value: UInt16) { append(bigEndian: value) }

    mutating func u32(_ value: UInt32) { append(bigEndian: value) }

    mutating func u64(_ value: UInt64) { append(bigEndian: value) }

    mutating func i64(_ value: Int64) { append(bigEndian: value) }

    mutating func raw(_ bytes: some DataProtocol) { data.append(contentsOf: bytes) }

    /// A UTF-8 string with a 16-bit length prefix.
    mutating func string(_ value: String) {
        let utf8 = Data(value.utf8)
        precondition(utf8.count <= Int(UInt16.max))
        u16(UInt16(utf8.count))
        raw(utf8)
    }

    private mutating func append<T: FixedWidthInteger>(bigEndian value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}

struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: some DataProtocol) { bytes = Array(data) }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws(EnvelopeError) -> UInt8 { try take(1).first! }

    mutating func u16() throws(EnvelopeError) -> UInt16 { try integer() }

    mutating func u32() throws(EnvelopeError) -> UInt32 { try integer() }

    mutating func u64() throws(EnvelopeError) -> UInt64 { try integer() }

    mutating func i64() throws(EnvelopeError) -> Int64 { try integer() }

    mutating func raw(_ count: Int) throws(EnvelopeError) -> Data { Data(try take(count)) }

    mutating func string() throws(EnvelopeError) -> String {
        let count = Int(try u16())
        guard let value = String(validating: try take(count), as: UTF8.self) else { throw .malformed }
        return value
    }

    private mutating func integer<T: FixedWidthInteger>() throws(EnvelopeError) -> T {
        try take(MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T($1) }
    }

    private mutating func take(_ count: Int) throws(EnvelopeError) -> ArraySlice<UInt8> {
        guard count >= 0, count <= remaining else { throw .truncated }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }
}

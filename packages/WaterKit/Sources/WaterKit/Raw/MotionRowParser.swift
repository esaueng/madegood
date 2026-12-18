import Foundation

extension RawFormat.MotionLine {
    /// Reads a version 3 or 4 motion row, a JSON array of exactly 14 numbers, without
    /// `JSONDecoder`, which spends most of a long recording's read time on it (#244).
    ///
    /// Returns nil for anything else: an object row (versions 1 and 2), any other shape, a
    /// number outside JSON's grammar, or one that overflows or underflows a `Double`. The
    /// caller then decodes the line with `JSONDecoder`, which accepts or rejects it exactly
    /// as before. A row this reads gives the same values, to the bit, as `JSONDecoder`.
    static func parseRow(_ line: Data) -> RawFormat.MotionLine? {
        line.withUnsafeBytes { bytes -> RawFormat.MotionLine? in
            var reader = RowReader(bytes: bytes)
            return reader.row()
        }
    }
}

/// A cursor over one line's bytes for `RawFormat.MotionLine.parseRow`.
private struct RowReader {
    let bytes: UnsafeRawBufferPointer
    var index = 0

    init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    static let valueCount = 14

    mutating func row() -> RawFormat.MotionLine? {
        skipWhitespace()
        guard take(UInt8(ascii: "[")) else { return nil }
        var values: [Double] = []
        values.reserveCapacity(Self.valueCount)
        for position in 0..<Self.valueCount {
            skipWhitespace()
            guard let value = number() else { return nil }
            values.append(value)
            skipWhitespace()
            guard take(position < Self.valueCount - 1 ? UInt8(ascii: ",") : UInt8(ascii: "]")) else { return nil }
        }
        skipWhitespace()
        guard index == bytes.count else { return nil }
        return RawFormat.MotionLine(values: values)
    }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard current == byte else { return false }
        index += 1
        return true
    }

    /// JSON's insignificant whitespace: space, tab, line feed, carriage return.
    private mutating func skipWhitespace() {
        while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
    }

    private static func isDigit(_ byte: UInt8?) -> Bool {
        guard let byte else { return false }
        return byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    /// One number in JSON's grammar, `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`,
    /// converted with correct rounding as `JSONDecoder` converts it. Nil when the grammar
    /// doesn't match, or when the value isn't a finite, normal `Double` or an exact zero.
    private mutating func number() -> Double? {
        let start = index
        let negative = take(UInt8(ascii: "-"))
        // The decimal digits as an integer, while they fit, and the power of ten they need.
        var mantissa: UInt64 = 0
        var fits = true
        var nonzeroDigit = false
        var scale = 0
        func digit(fraction: Bool) {
            let value = UInt64(bytes[index] - UInt8(ascii: "0"))
            if value != 0 { nonzeroDigit = true }
            if fits {
                let (times10, overflow1) = mantissa.multipliedReportingOverflow(by: 10)
                let (sum, overflow2) = times10.addingReportingOverflow(value)
                if overflow1 || overflow2 { fits = false } else { mantissa = sum }
            }
            if fraction { scale -= 1 }
            index += 1
        }
        if current == UInt8(ascii: "0") {
            // A leading zero stands alone: "01" isn't JSON.
            index += 1
        } else if Self.isDigit(current) {
            while Self.isDigit(current) { digit(fraction: false) }
        } else {
            return nil
        }
        if take(UInt8(ascii: ".")) {
            guard Self.isDigit(current) else { return nil }
            while Self.isDigit(current) { digit(fraction: true) }
        }
        if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
            index += 1
            let negativeExponent = current == UInt8(ascii: "-")
            if current == UInt8(ascii: "+") || negativeExponent { index += 1 }
            guard Self.isDigit(current) else { return nil }
            var exponent = 0
            while Self.isDigit(current) {
                // A longer exponent would overflow: the conversion below takes the text as it
                // is, as the scale can no longer be trusted.
                if exponent < 100_000 {
                    exponent = exponent * 10 + Int(bytes[index] - UInt8(ascii: "0"))
                } else {
                    fits = false
                }
                index += 1
            }
            scale += negativeExponent ? -exponent : exponent
        }
        if mantissa == 0 && !nonzeroDigit { return negative ? -0.0 : 0 }
        // Clinger's fast path: an integer below 2^53 and a power of ten up to 10^22 are both
        // exact doubles, so one multiplication or division rounds once, correctly.
        if fits, mantissa <= 1 << 53, (-22...22).contains(scale) {
            let power = Self.powersOfTen[abs(scale)]
            let magnitude = scale < 0 ? Double(mantissa) / power : Double(mantissa) * power
            return negative ? -magnitude : magnitude
        }
        let text = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self)
        guard let value = Double(text), value.isFinite else { return nil }
        // Underflow to zero or to a subnormal: left to JSONDecoder, whatever it decides.
        if value == 0 { return nil }
        return value.magnitude >= Double.leastNormalMagnitude ? value : nil
    }

    /// 10^0 through 10^22, each exact as a `Double`.
    private static let powersOfTen: [Double] = (0...22).map { exponent in
        (0..<exponent).reduce(1.0) { value, _ in value * 10 }
    }
}

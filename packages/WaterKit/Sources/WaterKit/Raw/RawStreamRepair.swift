import CZlib
import Foundation

/// Makes a gzipped stream file safe to append to after the app stopped mid-write
/// (`RecordingContinuation`). `RawStreamWriter` writes one gzip member per flush, and readers
/// stop at the first damaged one, so anything appended behind a torn member would be lost.
public enum RawStreamRepair {
    public enum Error: Swift.Error, Equatable {
        /// The file holds no member the recorder wrote.
        case unrecognized(String)
    }

    /// The gzip header `Gzip.compress` writes, without its last byte (the OS, which differs
    /// between platforms): no optional fields and no modification time.
    private static let header = Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0])

    /// Cuts a torn last member off `url` and writes the complete lines it held back as a
    /// member of their own; a last line that was cut off is dropped. An undamaged file is not
    /// touched. Only the last member is inflated, so this is quick for a long recording.
    /// Returns the last complete line, or nil when there is no file or no line.
    @discardableResult
    public static func repair(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !file.isEmpty else { return nil }
        guard let start = file.range(of: header, options: .backwards)?.lowerBound else {
            // Too short to hold a member: the very first write was cut off.
            guard file.count <= header.count + 1 else { throw Error.unrecognized(url.lastPathComponent) }
            try truncate(url, to: 0)
            return nil
        }
        let member = try Gzip.inflateFirstMember(Data(file[start...]))
        if let length = member.length {
            // What follows it is a header cut off, or padding a power loss left.
            let end = start + length
            if end < file.endIndex { try truncate(url, to: end) }
            if let line = completeLines(member.data).last { return line }
            // An empty member, which the recorder never writes.
            throw Error.unrecognized(url.lastPathComponent)
        }
        let lines = completeLines(member.data)
        let salvaged = lines.isEmpty ? nil : try Gzip.compress(Data(lines.joined(separator: [0x0A])) + [0x0A])
        try truncate(url, to: start, appending: salvaged)
        if let last = lines.last { return last }
        return start > 0 ? try repair(url) : nil
    }

    /// The lines of `data` that end in a newline and are JSON, up to the first that is not.
    private static func completeLines(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var start = data.startIndex
        while let end = data[start...].firstIndex(of: 0x0A) {
            let line = Data(data[start..<end])
            guard (try? JSONSerialization.jsonObject(with: line)) != nil else { break }
            lines.append(line)
            start = data.index(after: end)
        }
        return lines
    }

    private static func truncate(_ url: URL, to offset: Int, appending data: Data? = nil) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        if let data {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        }
        try handle.synchronize()
    }
}

extension Gzip {
    /// Inflates the first member of `data`. `length` is its size in `data`, or nil when it is
    /// cut off or damaged; `data` then holds what could be read of it.
    static func inflateFirstMember(_ data: Data) throws -> (data: Data, length: Int?) {
        guard let inputSize = uInt(exactly: data.count) else { throw Error.inputTooLarge }
        var stream = z_stream()
        let initStatus = czlib_inflate_init_gzip(&stream)
        guard initStatus == Z_OK else { throw Error.initFailed(initStatus) }
        defer { inflateEnd(&stream) }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        return data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = inputSize
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(out.count)
                    let status = inflate(&stream, Z_NO_FLUSH)
                    output.append(out.baseAddress!, count: out.count - Int(stream.avail_out))
                    return status
                }
                switch status {
                case Z_OK: continue
                case Z_STREAM_END: return (output, input.count - Int(stream.avail_in))
                default: return (output, nil)
                }
            }
        }
    }
}

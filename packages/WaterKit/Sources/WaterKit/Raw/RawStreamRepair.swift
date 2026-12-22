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

    /// Prefix of the copy a repair is made in, beside the original. Not a recording's file
    /// name, so no reader, transfer or export takes it. One left by a crash is removed by the
    /// next repair of the stream, or by `removeLeftovers`.
    static let temporaryPrefix = ".repair-"

    static func temporaryURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(temporaryPrefix + url.lastPathComponent)
    }

    /// Removes what a repair cut short left in a recording's folder. Not while one runs.
    public static func removeLeftovers(in folder: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(temporaryPrefix) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Cuts a torn last member off `url`, with the complete lines it held kept as a member of
    /// their own; a last line that was cut off is dropped. An undamaged file is not touched.
    /// Only the last member is inflated, so this is quick for a long recording.
    /// Returns the last complete line, or nil when there is no file or no line.
    ///
    /// The repaired file replaces the original in one step, so a crash at any moment, a full
    /// disk or any other failure leaves the original as it was, byte for byte.
    @discardableResult
    public static func repair(_ url: URL) throws -> Data? {
        try repair(url) { try $0.write(contentsOf: $1) }
    }

    /// `write` puts the kept lines at the end of the copy; tests make it fail.
    static func repair(_ url: URL, write: (FileHandle, Data) throws -> Void) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        var kept = file.endIndex
        while kept > file.startIndex {
            guard let start = file[..<kept].range(of: header, options: .backwards)?.lowerBound else {
                // Too short to hold a member: the very first write was cut off.
                guard kept <= header.count + 1 else { throw Error.unrecognized(url.lastPathComponent) }
                break
            }
            let member = try Gzip.inflateFirstMember(Data(file[start..<kept]))
            let lines = completeLines(member.data)
            if let length = member.length {
                // An empty member is one the recorder never writes.
                guard let last = lines.last else { throw Error.unrecognized(url.lastPathComponent) }
                // What follows it is a header cut off, or padding a power loss left.
                let end = start + length
                if end < file.endIndex { try replace(url, keeping: end, write: write) }
                return last
            }
            if let last = lines.last {
                let salvaged = try Gzip.compress(Data(lines.joined(separator: [0x0A])) + [0x0A])
                try replace(url, keeping: start, adding: salvaged, write: write)
                return last
            }
            // Nothing in it can be read: the member before it is the last.
            kept = start
        }
        if !file.isEmpty { try replace(url, keeping: 0, write: write) }
        return nil
    }

    /// The lines of `data` that are JSON, as a reader takes them: another one is skipped, and
    /// so is a last one that was cut off (a row is an object or an array, which no cut leaves
    /// valid).
    private static func completeLines(_ data: Data) -> [Data] {
        data.split(separator: 0x0A).map { Data($0) }.filter { (try? JSONSerialization.jsonObject(with: $0)) != nil }
    }

    /// Replaces `url` with its first `length` bytes and `data`. The copy shares the original's
    /// blocks where the file system can (APFS) and is copied outside this process's memory
    /// elsewhere. It is on disk before it takes the original's name.
    private static func replace(
        _ url: URL, keeping length: Int, adding data: Data? = nil, write: (FileHandle, Data) throws -> Void
    ) throws {
        let fm = FileManager.default
        let copy = temporaryURL(for: url)
        if fm.fileExists(atPath: copy.path) { try fm.removeItem(at: copy) }
        do {
            try fm.copyItem(at: url, to: copy)
            let handle = try FileHandle(forWritingTo: copy)
            do {
                try handle.truncate(atOffset: UInt64(length))
                if let data {
                    try handle.seekToEnd()
                    try write(handle, data)
                }
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard rename(copy.path, url.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            try? fm.removeItem(at: copy)
            throw error
        }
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
